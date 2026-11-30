//! WHATWG `text/event-stream` (Server-Sent Events) parser and transport client.

#[cfg(all(not(target_arch = "wasm32"), feature = "native"))]
use std::fmt;
use std::sync::{Arc, OnceLock};

use bytes::Bytes;
use futures_util::stream::{self, Stream, StreamExt};
use http::{HeaderMap, Request, Response, StatusCode, header::CONTENT_TYPE};

use super::{DynHttpTransport, RedirectPolicy, SendOptions, TransportError, send_with_redirects};
#[cfg(all(not(target_arch = "wasm32"), feature = "native"))]
use super::{
    native::{FilteringDns, map_reqwest},
    policy::{retain_anonymous_headers, validate_request_uri},
};

/// Default per-event/per-line byte ceiling (8 MiB), matching Swift `ServerSentEventParser`.
pub const DEFAULT_MAXIMUM_EVENT_BYTES: usize = 8 * 1024 * 1024;

/// Default post-UTF-8 byte ceiling for `id:` (`last_event_id`) fields (4 KiB).
pub const DEFAULT_MAXIMUM_EVENT_ID_BYTES: usize = 4 * 1024;

/// Default post-UTF-8 byte ceiling for `event:` (`event_type`) fields (4 KiB).
pub const DEFAULT_MAXIMUM_EVENT_TYPE_BYTES: usize = 4 * 1024;

/// Default maximum number of events materialized in a single `consume` / `fetch_events` batch.
pub const DEFAULT_MAXIMUM_BATCH_EVENTS: usize = 16_384;

const MAX_RETAINED_LINE_CAPACITY: usize = 64 * 1024;

fn empty_event_id() -> Arc<str> {
    static EMPTY: OnceLock<Arc<str>> = OnceLock::new();
    Arc::clone(EMPTY.get_or_init(|| Arc::from("")))
}

/// Computes the exact UTF-8 byte length that `String::from_utf8_lossy(bytes)` will emit
/// without allocating.
fn lossy_utf8_byte_len(bytes: &[u8]) -> usize {
    let mut total = 0usize;
    for chunk in bytes.utf8_chunks() {
        total = total.saturating_add(chunk.valid().len());
        if !chunk.invalid().is_empty() {
            total = total.saturating_add(char::REPLACEMENT_CHARACTER.len_utf8());
        }
    }
    total
}

/// One decoded event from a `text/event-stream` body.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ServerSentEvent {
    /// Event type (`"message"` when the stream specifies no `event:` field).
    pub event_type: String,
    /// `data:` lines joined with `'\n'`.
    pub data: String,
    /// Last non-NUL `id:` seen on the stream at the time of dispatch.
    pub last_event_id: Arc<str>,
}

/// Errors produced while opening or parsing a `text/event-stream` response.
#[derive(Debug, Clone, PartialEq, Eq, thiserror::Error)]
#[non_exhaustive]
pub enum SseError {
    /// Underlying HTTP transport failure.
    #[error(transparent)]
    Transport(#[from] TransportError),
    /// Server returned a non-200 HTTP status.
    #[error("event stream connection failed with HTTP {status}")]
    HttpStatus {
        /// Status code returned by the server.
        status: StatusCode,
    },
    /// Response `Content-Type` header was not `text/event-stream`.
    #[error("expected Content-Type text/event-stream, got {actual:?}")]
    InvalidContentType {
        /// Actual header value if present.
        actual: Option<String>,
    },
    /// A line, metadata field, or accumulated event exceeded its byte ceiling.
    #[error("server-sent event exceeds {limit} bytes")]
    EventTooLarge {
        /// Maximum permitted bytes.
        limit: usize,
    },
    /// A single batch (`consume` or `fetch_events`) exceeded its maximum event count.
    #[error("server-sent event batch exceeds {limit} events")]
    TooManyEvents {
        /// Maximum permitted events per batch.
        limit: usize,
    },
}

/// Byte-by-byte streaming parser implementing WHATWG Server-Sent Events framing.
///
/// Handles CR, LF, and CRLF across chunk boundaries, decodes UTF-8 only on complete lines,
/// strips a single leading UTF-8 BOM, enforces post-UTF-8 decoded byte limits on `data:`,
/// `event:`, and `id:` fields, shares `last_event_id` across dispatched events in `O(1)` via
/// `Arc<str>`, and supports single-event incremental parsing via [`Self::consume_next`].
#[derive(Debug, Clone)]
pub struct ServerSentEventParser {
    maximum_event_bytes: usize,
    maximum_event_id_bytes: usize,
    maximum_event_type_bytes: usize,
    maximum_batch_events: usize,
    line: Vec<u8>,
    after_carriage_return: bool,
    at_stream_start: bool,
    data: String,
    data_bytes: usize,
    has_data: bool,
    event_type: String,
    last_event_id: Option<Arc<str>>,
}

impl Default for ServerSentEventParser {
    fn default() -> Self {
        Self::new(DEFAULT_MAXIMUM_EVENT_BYTES)
    }
}

impl ServerSentEventParser {
    /// Creates a parser bounding each line and event to `maximum_event_bytes`.
    #[must_use]
    pub const fn new(maximum_event_bytes: usize) -> Self {
        Self {
            maximum_event_bytes,
            maximum_event_id_bytes: DEFAULT_MAXIMUM_EVENT_ID_BYTES,
            maximum_event_type_bytes: DEFAULT_MAXIMUM_EVENT_TYPE_BYTES,
            maximum_batch_events: DEFAULT_MAXIMUM_BATCH_EVENTS,
            line: Vec::new(),
            after_carriage_return: false,
            at_stream_start: true,
            data: String::new(),
            data_bytes: 0,
            has_data: false,
            event_type: String::new(),
            last_event_id: None,
        }
    }

    /// Overrides the maximum post-UTF-8 bytes permitted for `id:` (`last_event_id`) values.
    #[must_use]
    pub const fn with_maximum_event_id_bytes(mut self, limit: usize) -> Self {
        self.maximum_event_id_bytes = limit;
        self
    }

    /// Overrides the maximum post-UTF-8 bytes permitted for `event:` (`event_type`) values.
    #[must_use]
    pub const fn with_maximum_event_type_bytes(mut self, limit: usize) -> Self {
        self.maximum_event_type_bytes = limit;
        self
    }

    /// Overrides the maximum number of events materialized in a single [`Self::consume`] call.
    #[must_use]
    pub const fn with_maximum_batch_events(mut self, limit: usize) -> Self {
        self.maximum_batch_events = limit;
        self
    }

    /// Advances the parser through `bytes` until either one complete [`ServerSentEvent`] is
    /// dispatched or `bytes` is exhausted. Returns `(event, bytes_consumed)`.
    pub fn consume_next(
        &mut self,
        bytes: &[u8],
    ) -> Result<(Option<ServerSentEvent>, usize), SseError> {
        for (index, &byte) in bytes.iter().enumerate() {
            let consumed = index + 1;
            if self.after_carriage_return {
                self.after_carriage_return = false;
                if byte == b'\n' {
                    continue;
                }
            }
            match byte {
                b'\r' => {
                    self.after_carriage_return = true;
                    if let Some(event) = self.end_line()? {
                        return Ok((Some(event), consumed));
                    }
                }
                b'\n' => {
                    if let Some(event) = self.end_line()? {
                        return Ok((Some(event), consumed));
                    }
                }
                _ => {
                    self.line.push(byte);
                    if self.line.len() > self.maximum_event_bytes {
                        self.line = Vec::new();
                        return Err(SseError::EventTooLarge {
                            limit: self.maximum_event_bytes,
                        });
                    }
                }
            }
        }
        Ok((None, bytes.len()))
    }

    /// Feeds the next body chunk and returns all events completed within it, bounded by the
    /// configured maximum batch event count (default [`DEFAULT_MAXIMUM_BATCH_EVENTS`]).
    pub fn consume(&mut self, bytes: &[u8]) -> Result<Vec<ServerSentEvent>, SseError> {
        let mut events = Vec::new();
        let mut offset = 0;
        while offset < bytes.len() {
            let (event, consumed) = self.consume_next(&bytes[offset..])?;
            offset += consumed;
            if let Some(event) = event {
                if events.len() >= self.maximum_batch_events {
                    return Err(SseError::TooManyEvents {
                        limit: self.maximum_batch_events,
                    });
                }
                events.push(event);
            }
        }
        Ok(events)
    }

    fn clear_line(&mut self) {
        self.line.clear();
        if self.line.capacity() > MAX_RETAINED_LINE_CAPACITY {
            self.line.shrink_to(MAX_RETAINED_LINE_CAPACITY);
        }
    }

    fn end_line(&mut self) -> Result<Option<ServerSentEvent>, SseError> {
        let mut bytes: &[u8] = &self.line;
        if self.at_stream_start {
            self.at_stream_start = false;
            if let Some(stripped) = bytes.strip_prefix(&[0xEF, 0xBB, 0xBF]) {
                bytes = stripped;
            }
        }
        if bytes.is_empty() {
            self.clear_line();
            return Ok(self.dispatch());
        }
        if bytes.first() == Some(&b':') {
            self.clear_line();
            return Ok(None);
        }

        let (field, value) = if let Some(colon) = bytes.iter().position(|&b| b == b':') {
            let field = &bytes[..colon];
            let mut value = &bytes[colon + 1..];
            if let Some(rest) = value.strip_prefix(b" ") {
                value = rest;
            }
            (field, value)
        } else {
            (bytes, &[][..])
        };

        match field {
            b"event" => {
                let limit = self.maximum_event_type_bytes.min(self.maximum_event_bytes);
                let decoded_len = lossy_utf8_byte_len(value);
                if decoded_len > limit {
                    self.clear_line();
                    return Err(SseError::EventTooLarge { limit });
                }
                if self.data_bytes.saturating_add(decoded_len) > self.maximum_event_bytes {
                    self.clear_line();
                    return Err(SseError::EventTooLarge {
                        limit: self.maximum_event_bytes,
                    });
                }
                self.event_type = String::from_utf8_lossy(value).into_owned();
            }
            b"data" => {
                let decoded_len = lossy_utf8_byte_len(value);
                let next_data_bytes = self
                    .data_bytes
                    .saturating_add(decoded_len)
                    .saturating_add(1);
                if next_data_bytes.saturating_add(self.event_type.len()) > self.maximum_event_bytes
                {
                    self.clear_line();
                    return Err(SseError::EventTooLarge {
                        limit: self.maximum_event_bytes,
                    });
                }
                self.data_bytes = next_data_bytes;
                self.data.push_str(&String::from_utf8_lossy(value));
                self.data.push('\n');
                self.has_data = true;
            }
            b"id" if !value.contains(&0) => {
                let limit = self.maximum_event_id_bytes.min(self.maximum_event_bytes);
                let decoded_len = lossy_utf8_byte_len(value);
                if decoded_len > limit {
                    self.clear_line();
                    return Err(SseError::EventTooLarge { limit });
                }
                self.last_event_id = if decoded_len == 0 {
                    None
                } else {
                    Some(Arc::from(String::from_utf8_lossy(value).as_ref()))
                };
            }
            _ => {}
        }

        self.clear_line();
        Ok(None)
    }

    fn dispatch(&mut self) -> Option<ServerSentEvent> {
        let has_data = self.has_data;
        let event_type = std::mem::take(&mut self.event_type);
        let mut data = std::mem::take(&mut self.data);
        self.data_bytes = 0;
        self.has_data = false;

        if !has_data {
            return None;
        }
        if data.ends_with('\n') {
            data.pop();
        }
        Some(ServerSentEvent {
            event_type: if event_type.is_empty() {
                "message".to_owned()
            } else {
                event_type
            },
            data,
            last_event_id: self
                .last_event_id
                .as_ref()
                .map_or_else(empty_event_id, Arc::clone),
        })
    }
}

/// Validates HTTP status (`200 OK`) and `Content-Type: text/event-stream` for an SSE response.
pub fn validate_sse_response_headers(
    status: StatusCode,
    headers: &HeaderMap,
) -> Result<(), SseError> {
    if status != StatusCode::OK {
        return Err(SseError::HttpStatus { status });
    }
    let content_type = headers
        .get(CONTENT_TYPE)
        .and_then(|value| value.to_str().ok())
        .map(str::to_owned);
    let essence = content_type
        .as_deref()
        .and_then(|raw| raw.split(';').next())
        .map_or("", str::trim);
    if !essence.eq_ignore_ascii_case("text/event-stream") {
        return Err(SseError::InvalidContentType {
            actual: content_type,
        });
    }
    Ok(())
}

/// Sends a request via any [`DynHttpTransport`] with redirects disabled, validates SSE headers,
/// and parses all events from the returned body.
pub async fn fetch_events(
    transport: &dyn DynHttpTransport,
    request: Request<Bytes>,
    options: &SendOptions,
    maximum_event_bytes: usize,
) -> Result<Vec<ServerSentEvent>, SseError> {
    let response = send_with_redirects(transport, request, options, RedirectPolicy::Never).await?;
    validate_sse_response_headers(response.status(), response.headers())?;
    let mut parser = ServerSentEventParser::new(maximum_event_bytes);
    parser.consume(response.body())
}

/// Sends a request via any [`DynHttpTransport`] with redirects disabled, validates SSE headers,
/// and yields events incrementally without materializing the entire batch in memory at once.
pub fn events_via_transport<'a>(
    transport: &'a dyn DynHttpTransport,
    request: Request<Bytes>,
    options: &'a SendOptions,
    maximum_event_bytes: usize,
) -> impl Stream<Item = Result<ServerSentEvent, SseError>> + 'a {
    let response_fut = async move {
        let response =
            send_with_redirects(transport, request, options, RedirectPolicy::Never).await?;
        validate_sse_response_headers(response.status(), response.headers())?;
        Ok::<Bytes, SseError>(response.into_body())
    };
    stream::once(response_fut).flat_map(move |result| match result {
        Ok(body) => {
            let parser = ServerSentEventParser::new(maximum_event_bytes);
            stream::unfold(
                (body, 0usize, parser, false),
                |(body, mut offset, mut parser, done)| async move {
                    if done {
                        return None;
                    }
                    while offset < body.len() {
                        match parser.consume_next(&body[offset..]) {
                            Ok((Some(event), consumed)) => {
                                offset += consumed;
                                return Some((Ok(event), (body, offset, parser, false)));
                            }
                            Ok((None, consumed)) => {
                                offset += consumed;
                            }
                            Err(error) => {
                                return Some((Err(error), (Bytes::new(), 0, parser, true)));
                            }
                        }
                    }
                    None
                },
            )
            .left_stream()
        }
        Err(error) => stream::once(async move { Err(error) }).right_stream(),
    })
}

/// Helper for streaming SSE events incrementally over native `reqwest::Client`.
#[cfg(all(not(target_arch = "wasm32"), feature = "native"))]
pub struct NativeSseClient {
    client: reqwest::Client,
}

#[cfg(all(not(target_arch = "wasm32"), feature = "native"))]
impl fmt::Debug for NativeSseClient {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("NativeSseClient").finish_non_exhaustive()
    }
}

#[cfg(all(not(target_arch = "wasm32"), feature = "native"))]
impl NativeSseClient {
    /// Builds a redirect-free `reqwest` SSE client enforcing `validate_resolved_addresses` on `dns`.
    pub fn new(dns: impl crate::identity::DnsResolver + 'static) -> Result<Self, TransportError> {
        let client = reqwest::Client::builder()
            .redirect(reqwest::redirect::Policy::none())
            .retry(reqwest::retry::never())
            .no_proxy()
            // Never decompress: another crate enabling a `reqwest` compression
            // feature would otherwise let a server expand a small body without
            // bound, past the event-size limits enforced on the raw stream.
            .no_gzip()
            .no_brotli()
            .no_deflate()
            .no_zstd()
            .dns_resolver(Arc::new(FilteringDns(Arc::new(dns))))
            .build()
            .map_err(map_reqwest)?;
        Ok(Self { client })
    }

    /// Creates a client backed by the system resolver with DNS policy enforcement (redirect-free, no proxy).
    pub fn system() -> Result<Self, TransportError> {
        let resolver = crate::identity::HickoryResolver::system()
            .map_err(|error| TransportError::Connect(error.to_string()))?;
        Self::new(resolver)
    }

    /// Opens an incremental `text/event-stream` response without following redirects.
    pub async fn connect(
        &self,
        request: Request<Bytes>,
        options: &SendOptions,
        maximum_event_bytes: usize,
    ) -> Result<NativeSseStream, SseError> {
        let (mut parts, body) = request.into_parts();
        let (url, origin) = validate_request_uri(&parts.uri, options)
            .map_err(|error| TransportError::PolicyViolation(error.to_string()))?;
        if !matches!(origin.scheme(), "http" | "https") {
            return Err(TransportError::InvalidRequest(
                "SSE client requires HTTP or HTTPS".to_owned(),
            )
            .into());
        }
        if options.anonymous {
            retain_anonymous_headers(&mut parts.headers);
        }
        parts.headers.remove(http::header::HOST);
        let mut req = self
            .client
            .request(parts.method, url)
            .headers(parts.headers);
        if let Some(timeout) = options.timeout {
            req = req.timeout(timeout);
        }
        if !body.is_empty() {
            req = req.body(body);
        }
        let response = req.send().await.map_err(map_reqwest)?;
        let status = response.status();
        let headers = response.headers().clone();
        validate_sse_response_headers(status, &headers)?;
        Ok(NativeSseStream {
            response,
            parser: ServerSentEventParser::new(maximum_event_bytes),
            chunk: Bytes::new(),
            chunk_offset: 0,
            eof: false,
        })
    }
}

/// Incremental native SSE event stream.
#[cfg(all(not(target_arch = "wasm32"), feature = "native"))]
pub struct NativeSseStream {
    response: reqwest::Response,
    parser: ServerSentEventParser,
    chunk: Bytes,
    chunk_offset: usize,
    eof: bool,
}

#[cfg(all(not(target_arch = "wasm32"), feature = "native"))]
impl fmt::Debug for NativeSseStream {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("NativeSseStream")
            .field("eof", &self.eof)
            .finish_non_exhaustive()
    }
}

#[cfg(all(not(target_arch = "wasm32"), feature = "native"))]
impl NativeSseStream {
    /// Reads and parses the next [`ServerSentEvent`] incrementally (one event at a time without
    /// eager chunk-wide `Vec` materialization), returning `Ok(None)` at clean EOF.
    pub async fn next_event(&mut self) -> Result<Option<ServerSentEvent>, SseError> {
        loop {
            if self.chunk_offset < self.chunk.len() {
                match self.parser.consume_next(&self.chunk[self.chunk_offset..]) {
                    Ok((Some(event), consumed)) => {
                        self.chunk_offset += consumed;
                        if self.chunk_offset >= self.chunk.len() {
                            self.chunk = Bytes::new();
                            self.chunk_offset = 0;
                        }
                        return Ok(Some(event));
                    }
                    Ok((None, consumed)) => {
                        self.chunk_offset += consumed;
                        if self.chunk_offset >= self.chunk.len() {
                            self.chunk = Bytes::new();
                            self.chunk_offset = 0;
                        }
                    }
                    Err(error) => {
                        self.chunk = Bytes::new();
                        self.chunk_offset = 0;
                        self.eof = true;
                        return Err(error);
                    }
                }
            }
            if self.eof {
                return Ok(None);
            }
            if let Some(chunk) =
                self.response.chunk().await.map_err(|error| {
                    TransportError::ConnectionLost(error.without_url().to_string())
                })?
            {
                self.chunk = chunk;
                self.chunk_offset = 0;
            } else {
                self.eof = true;
                return Ok(None);
            }
        }
    }
}

#[allow(dead_code)]
fn _assert_response_type(_: &Response<Bytes>) {}
