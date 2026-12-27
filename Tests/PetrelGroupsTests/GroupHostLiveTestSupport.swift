#if DEBUG && canImport(Darwin)
    import Crypto
    import Darwin
    import Foundation
    @testable import Petrel
    import PetrelCrypto

    struct LiveHTTPRequest {
        let method: String
        let path: String
        let query: String?
        let headers: [String: String]
        let body: Data
    }

    struct LiveHTTPResponse {
        let status: Int
        let headers: [String: String]
        let body: Data
    }

    final class LoopbackHTTPServer: @unchecked Sendable {
        typealias Handler = @Sendable (LiveHTTPRequest) -> LiveHTTPResponse

        let port: UInt16
        private let listenFD: Int32
        private let queue = DispatchQueue(label: "petrel.groups.live-e2e.http", attributes: .concurrent)
        private let stopFlag = NSLock()
        private var stopped = false
        private let handler: Handler

        init(handler: @escaping Handler) throws {
            self.handler = handler
            let (fd, boundPort) = try Self.openListeningSocket()
            listenFD = fd
            port = boundPort
            startAcceptLoop()
        }

        func stop() {
            stopFlag.withLock {
                if !stopped {
                    stopped = true
                    Darwin.shutdown(listenFD, SHUT_RDWR)
                    Darwin.close(listenFD)
                }
            }
        }

        deinit { stop() }

        private func isStopped() -> Bool {
            stopFlag.withLock { stopped }
        }

        private func startAcceptLoop() {
            queue.async { [weak self] in
                while let self, !self.isStopped() {
                    var clientAddr = sockaddr_in()
                    var len = socklen_t(MemoryLayout<sockaddr_in>.size)
                    let clientFD = withUnsafeMutablePointer(to: &clientAddr) {
                        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                            Darwin.accept(self.listenFD, $0, &len)
                        }
                    }
                    if clientFD < 0 {
                        if self.isStopped() { break }
                        continue
                    }
                    self.queue.async { self.serveConnection(clientFD) }
                }
            }
        }

        private func serveConnection(_ fd: Int32) {
            defer { Darwin.close(fd) }
            var noSigPipe: Int32 = 1
            setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
            guard let requestData = readHTTPRequest(fd: fd),
                  let request = parseHTTPRequest(requestData)
            else { return }
            let response = handler(request)
            sendHTTPResponse(response, to: fd)
        }

        private func parseHTTPRequest(_ requestData: Data) -> LiveHTTPRequest? {
            guard let headerEnd = requestData.range(of: Data("\r\n\r\n".utf8)),
                  let headStr = String(data: requestData[..<headerEnd.lowerBound], encoding: .utf8)
            else { return nil }
            let lines = headStr.components(separatedBy: "\r\n")
            guard let requestLine = lines.first else { return nil }
            let parts = requestLine.split(separator: " ", maxSplits: 2)
            guard parts.count >= 2 else { return nil }

            let target = String(parts[1])
            let (path, query): (String, String?) = if let qIdx = target.firstIndex(of: "?") {
                (String(target[..<qIdx]), String(target[target.index(after: qIdx)...]))
            } else {
                (target, nil)
            }
            var headers: [String: String] = [:]
            for line in lines.dropFirst() {
                guard let colon = line.firstIndex(of: ":") else { continue }
                let name = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
                headers[name] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            }
            return LiveHTTPRequest(
                method: String(parts[0]),
                path: path,
                query: query,
                headers: headers,
                body: Data(requestData[headerEnd.upperBound...])
            )
        }

        private func sendHTTPResponse(_ response: LiveHTTPResponse, to fd: Int32) {
            var head = "HTTP/1.1 \(response.status) \(reasonPhrase(response.status))\r\n"
            var merged = response.headers
            if merged["Content-Type"] == nil { merged["Content-Type"] = "application/json" }
            merged["Content-Length"] = "\(response.body.count)"
            merged["Connection"] = "close"
            for (key, value) in merged {
                head += "\(key): \(value)\r\n"
            }
            head += "\r\n"
            var wire = Data(head.utf8)
            wire.append(response.body)
            wire.withUnsafeBytes { raw in
                guard let base = raw.baseAddress else { return }
                var sent = 0
                while sent < raw.count {
                    let written = Darwin.send(fd, base.advanced(by: sent), raw.count - sent, 0)
                    if written <= 0 { break }
                    sent += written
                }
            }
        }

        private func readHTTPRequest(fd: Int32) -> Data? {
            var buffer = Data()
            var chunk = [UInt8](repeating: 0, count: 4096)
            var expectedBodyLength: Int?
            var headerEndOffset: Int?
            while true {
                let received = Darwin.recv(fd, &chunk, chunk.count, 0)
                if received <= 0 { break }
                buffer.append(chunk, count: received)
                if headerEndOffset == nil, let range = buffer.range(of: Data("\r\n\r\n".utf8)) {
                    headerEndOffset = range.upperBound
                    expectedBodyLength = parseContentLength(buffer[..<range.lowerBound])
                }
                if let headerEndOffset, buffer.count >= headerEndOffset + (expectedBodyLength ?? 0) {
                    break
                }
            }
            return buffer.isEmpty ? nil : buffer
        }

        private func parseContentLength(_ headerSlice: Data.SubSequence) -> Int? {
            guard let headerText = String(data: headerSlice, encoding: .utf8) else { return nil }
            for line in headerText.components(separatedBy: "\r\n").dropFirst() {
                guard let colon = line.firstIndex(of: ":"),
                      line[..<colon].trimmingCharacters(in: .whitespaces).lowercased() == "content-length"
                else { continue }
                return Int(line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces))
            }
            return nil
        }

        private func reasonPhrase(_ status: Int) -> String {
            switch status {
            case 200: "OK"
            case 201: "Created"
            case 400: "Bad Request"
            case 401: "Unauthorized"
            case 404: "Not Found"
            default: "Status"
            }
        }

        private static func openListeningSocket() throws -> (Int32, UInt16) {
            let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
            guard fd >= 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
            var one: Int32 = 1
            setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &one, socklen_t(MemoryLayout<Int32>.size))
            let boundPort = try bindLoopback(fd: fd)
            guard Darwin.listen(fd, 64) == 0 else {
                let err = errno
                Darwin.close(fd)
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(err))
            }
            return (fd, boundPort)
        }

        static func reserveFreeLoopbackPort() throws -> UInt16 {
            let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
            guard fd >= 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
            defer { Darwin.close(fd) }
            return try bindLoopback(fd: fd)
        }

        private static func bindLoopback(fd: Int32) throws -> UInt16 {
            var addr = sockaddr_in()
            addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            addr.sin_family = sa_family_t(AF_INET)
            addr.sin_port = 0
            addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
            let bindResult = withUnsafePointer(to: &addr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
            guard bindResult == 0 else {
                let err = errno
                Darwin.close(fd)
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(err))
            }
            var bound = sockaddr_in()
            var len = socklen_t(MemoryLayout<sockaddr_in>.size)
            let nameResult = withUnsafeMutablePointer(to: &bound) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.getsockname(fd, $0, &len)
                }
            }
            guard nameResult == 0 else {
                let err = errno
                Darwin.close(fd)
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(err))
            }
            return UInt16(bigEndian: bound.sin_port)
        }
    }
#endif
