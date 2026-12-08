# Recorded AppView responses

Real responses captured unauthenticated from the public Bluesky AppView
(`https://public.api.bsky.app`) with no credentials, tokens, or private accounts.
Full machine-readable metadata (endpoint, query parameters, UTC recording timestamp,
sanitization record, exact byte size, SHA-256 digest, observed labels, scripts, and
`$type` identifiers) is stored in [`manifest.json`](manifest.json) and verified by
`Tests/PetrelTests/NewCodableCorpusDifferentialTests.swift`.

- **Opt-out privacy sanitization, live regex DID audit & coverage restoration (2026-12-08):**
  - Pass 1 stripped all **94 inline-profile accounts carrying the `!no-unauthenticated` opt-out label** (111 label occurrences) and re-recorded `author-feed-jp.json` and `thread-bsky-announcement.json` from verified official accounts (`jp.bsky.app`, `bsky.app`) to restore `recordWithMedia`, `embed.record` (`viewRecord`), and `app.bsky.feed.post#replyRef` coverage.
  - Pass 2 regex-extracted **every** `did:plc:[a-z2-7]{24}` and `did:web:[a-zA-Z0-9._:%-]+` substring anywhere across all 18 fixtures (including bare AT-URIs, `replyRef`s, mention facets, and `threadgate.record.hiddenReplies`) and verified 100% live against unauthenticated `https://public.api.bsky.app/xrpc/app.bsky.actor.getProfiles`. That pass caught and removed **7 additional opted-out bare-reference DIDs** (4 in `author-feed-bsky.json` `hiddenReplies`, 1 in `thread-bsky-announcement.json` `hiddenReplies`, 1 mention facet in `thread-long-deep.json`, and 1 deleted-parent author in `thread-not-found-parent.json`, which was re-recorded from an unmodified `jay.bsky.team` thread whose deleted parent belongs to a live-verified opted-in account) plus **3 suspended/unresolvable (`AccountTakedown`) DIDs** (1 in `author-feed-bsky.json` `hiddenReplies`, 1 in `thread-bsky-announcement.json` `hiddenReplies`, and 1 leaf reply in `thread-bsky-announcement.json`).
  - **100% of all 395 unique DIDs** (393 `did:plc`, including 3 public labeler services `moderation.bsky.app`, `skywatch.blue`, and `gnl-labeler.bsky.social`, plus 2 `did:web` feed-generator services `did:web:attie.ai` and `did:web:feeds.bluesky.day`) resolve live on `https://public.api.bsky.app` with **0 `!no-unauthenticated` opt-outs** and **0 unresolvable DIDs**, and are recorded in `manifest.json`'s `verifiedLiveDids`.
  - **Re-verification:** Run `python3 Scripts/verify-corpus-optouts.py` (stdlib Python 3, zero external deps) or `PETREL_LIVE_CORPUS_CHECK=1 swift test --filter NewCodableCorpusDifferentialTests`. Offline `NewCodableCorpusDifferentialTests` always asserts **0** `!no-unauthenticated` labels, **0** credentials/JWTs/tokens/private emails, **100% regex-DID membership in `manifest.json`'s `verifiedLiveDids`**, and full 43-`$type` / embed coverage.
- **Audit of `author-feed-jp.json`'s 4 `viewer` objects:** `author-feed-jp.json` contains 4 `viewer` keys at `$.feed[17].post.embed.record.embeds[0].record.record.feeds[0..1].{viewer,creator.viewer}`. Verified verbatim against a live unauthenticated `GET https://public.api.bsky.app/xrpc/app.bsky.feed.getAuthorFeed?actor=jp.bsky.app&limit=30` (zero auth headers): they come directly from `bsky.app`'s public `app.bsky.graph.starterpack` repository record (`at://did:plc:z72i7hdynmk6r22z27h6tvur/app.bsky.graph.starterpack/3mzdvli2fkq23`), which stored two `GeneratorView` snapshots inside `record.feeds`. `feeds[*].viewer` is `{}` and `feeds[*].creator.viewer` contains only public boolean defaults (`blockedBy: false`, `muted: false`, `mutedOnlyQuoteposts: false`, `mutedOnlyReposts: false`) plus the public follow record URI `at://did:plc:qrllvid7s54k4hnwtqxwetrf/app.bsky.graph.follow/3jufl6deya42p` (`joshuajfriedman.com` following `bsky.app`). Zero auth credentials or private viewer state exist anywhere in the corpus.
- `profile.json` and `labeler-services.json` were recorded on 2026-11-11 (re-indented;
  the profile's transient `status` entry was omitted), contained zero opted-out accounts,
  remain byte-identical, and are also exercised by `Tests/PetrelTests/BskyRecordedFixtureTests.swift`.
- All remaining 16 fixtures were recorded as minified wire JSON from
  `https://public.api.bsky.app` on 2026-12-07 (with opted-out entries pruned from 9 files
  while keeping every surviving entry byte-for-byte faithful to wire JSON).

## Corpus Manifest (18 fixtures, 996,372 bytes, 395 live-verified DIDs, 43 distinct `$type`s)

| File | Endpoint | Bytes | Recorded | Coverage highlights |
|---|---:|---:|---|---|
| `profile.json` | `app.bsky.actor.getProfile` | 1,217 | 2026-11-11 | `bsky.app` profile (`pinnedPost`, `verification`, `associated`); used by `BskyRecordedFixtureTests` |
| `profile-jp.json` | `app.bsky.actor.getProfile` | 1,806 | 2026-12-07 | `jp.bsky.app` official Japanese profile (CJK/kana/emoji, `pinnedPost`, `verification`) |
| `profile-labeler.json` | `app.bsky.actor.getProfile` | 962 | 2026-12-07 | `skywatch.blue` public labeler profile (`associated.labeler=true`) |
| `profiles-batch.json` | `app.bsky.actor.getProfiles` | 13,197 | 2026-12-07 | 9 public actors across Latin, Japanese, Arabic RTL, Korean Hangul, and Emoji; labelers, `status`, `verification` |
| `labeler-services.json` | `app.bsky.labeler.getServices` | 10,183 | 2026-11-11 | Bluesky moderation labeler definitions; used by `BskyRecordedFixtureTests` |
| `author-feed-bsky.json` | `app.bsky.feed.getAuthorFeed` | 140,768 | 2026-12-08 | `bsky.app` (`includePins=true`, 25 items; 1 opted-out repost stripped + 5 opted-out/suspended `hiddenReplies` URIs pruned): `reasonPin`, `reasonRepost`, images/video/external/record embeds, `threadgate`, `generatorView`, facets, `actor.status` |
| `author-feed-jp.json` | `app.bsky.feed.getAuthorFeed` | 156,942 | 2026-12-08 | `jp.bsky.app` (`limit=30`, 21 items; 9 items referencing opted-out accounts filtered pre-write): Japanese text + multi-byte UTF-8 facets (`link`/`mention`/`tag`), `images`, `video`, `external` + `viewArticle`, `record` (`viewRecord`), `recordWithMedia` (`external` + `viewRecord`), `starterPackViewBasic`, `actor.status` |
| `author-feed-arabic.json` | `app.bsky.feed.getAuthorFeed` | 19,690 | 2026-12-07 | `alarabiyanet.bsky.social`: Arabic RTL text, RTL hashtag facets, `images` embeds |
| `feed-whats-hot.json` | `app.bsky.feed.getFeed` | 68,605 | 2026-12-07 | Bluesky What's Hot public feed (23 items; 2 opted-out posts stripped): all 5 classic embed kinds (`images`, `video`, `external`, `record`, `recordWithMedia`) + `app.bsky.embed.gallery`, video `#caption`, facets, Japanese/emoji posts |
| `feed-science.json` | `app.bsky.feed.getFeed` | 34,655 | 2026-12-07 | Public Science feed (13 items; 2 opted-out posts stripped): `images`, `video`, `external`, `record` embeds, all 3 facet kinds, `vip-protection` label |
| `feed-ja-news.json` | `app.bsky.feed.getFeed` | 35,798 | 2026-12-07 | Public Japanese news feed: dense CJK/kana text, full-width punctuation, `external` embeds |
| `thread-long-deep.json` | `app.bsky.feed.getPostThread` | 242,021 | 2026-12-07 | Deep multi-branch thread (175 nodes, max depth 9 after pruning opted-out reply subtrees and 1 leaf mention of an opted-out bare DID); video/images/external/record embeds, facets, labels (`bot`, `rude`), Cyrillic/Emoji replies |
| `thread-bsky-announcement.json` | `app.bsky.feed.getPostThread` | 217,144 | 2026-12-08 | Official `bsky.app` announcement thread (`3mxovjfvv4s2f`, 136 nodes, max depth 8; 58 opted-out reply nodes pruned pre-write + 1 suspended leaf reply & 2 opted-out/suspended `hiddenReplies` URIs pruned); `threadgate`, `images`, `external`, `record` (`viewRecord`), `recordWithMedia` (`images` + `viewRecord`), `replyRef`, `strongRef`, facets, labels (`bot`, `pet`, `bridged-from-bridgy-fed-activitypub`), CJK/Cyrillic/Emoji |
| `thread-not-found-parent.json` | `app.bsky.feed.getPostThread` | 1,889 | 2026-12-08 | Real `jay.bsky.team` thread (`3mxwrljdejs2u`, 2 nodes, unmodified unauthenticated wire response) containing an `app.bsky.feed.defs#notFoundPost` deleted parent node whose author DID resolves live as opted-in |
| `thread-blocked-node.json` | `app.bsky.feed.getPostThread` | 6,919 | 2026-12-07 | Real `jay.bsky.team` thread (5 nodes; 1 opted-out reply pruned) containing an `app.bsky.feed.defs#blockedPost` blocked node |
| `follows-bsky.json` | `app.bsky.graph.getFollows` | 21,592 | 2026-12-07 | `bsky.app` follows list (23 follows; 2 opted-out profiles stripped) with `subject`, `cursor`, avatars, `associated`, `verification`, `bot` label |
| `lists-curate.json` | `app.bsky.graph.getLists` | 4,865 | 2026-12-07 | `pfrazee.com` curated lists (`app.bsky.graph.defs#curatelist`) with creator profiles and item counts |
| `lists-moderation.json` | `app.bsky.graph.getLists` | 18,119 | 2026-12-07 | `skywatch.blue` moderation lists (`app.bsky.graph.defs#modlist`) with avatars, descriptions, facets |

## Endpoints intentionally left synthetic

The following endpoints cannot be recorded unauthenticated from `https://public.api.bsky.app`
and remain covered by synthetic fixtures in `Tests/PetrelTests/NewCodableCorpusDifferentialTests.swift`:

- `app.bsky.feed.getTimeline` — requires user authentication.
- `app.bsky.notification.listNotifications` — requires user authentication.
- `app.bsky.feed.searchPosts` — returned `HTTP 403 Forbidden` from the `public.api.bsky.app` CDN edge without authentication on 2026-12-07 (consistent with the lexicon note that `searchPosts` may require authentication).
