import Foundation
import Darwin
import React

@objc(TcpSocketModule)
class TcpSocketModule: RCTEventEmitter {
  private final class SocketState {
    let socketId: Int
    let serverId: Int
    let fd: Int32
    let remoteAddress: String
    let remotePort: Int
    let writeLock = NSLock()
    var closed = false

    init(socketId: Int, serverId: Int, fd: Int32, remoteAddress: String, remotePort: Int) {
      self.socketId = socketId
      self.serverId = serverId
      self.fd = fd
      self.remoteAddress = remoteAddress
      self.remotePort = remotePort
    }
  }

  private let lock = NSLock()
  private var servers: [Int: Int32] = [:]
  private var sockets: [Int: SocketState] = [:]
  private var nextServerId = 1
  private var nextSocketId = 1
  private var mjpegSocketId: Int = -1
  private var hasListeners = false

  override init() {
    super.init()
  }

  deinit {
    cleanup()
  }

  @objc override static func requiresMainQueueSetup() -> Bool {
    return false
  }

  override func supportedEvents() -> [String]! {
    return ["tcpConnection", "tcpData", "tcpError", "tcpClose"]
  }

  override func startObserving() {
    hasListeners = true
  }

  override func stopObserving() {
    hasListeners = false
  }

  private func emit(_ name: String, body: [String: Any]) {
    guard hasListeners else { return }
    sendEvent(withName: name, body: body)
  }

  private func setNoSigPipe(_ fd: Int32) {
    var one: Int32 = 1
    setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
  }

  private func cleanup() {
    lock.lock()
    mjpegSocketId = -1
    let serverFds = Array(servers.values)
    servers.removeAll()
    let allSockets = Array(sockets.values)
    sockets.removeAll()
    lock.unlock()

    for fd in serverFds {
      Darwin.close(fd)
    }
    for state in allSockets {
      state.writeLock.lock()
      if !state.closed {
        state.closed = true
        Darwin.close(state.fd)
      }
      state.writeLock.unlock()
    }
  }

  @objc func createServer(
    _ port: NSInteger,
    resolver resolve: @escaping RCTPromiseResolveBlock,
    rejecter reject: @escaping RCTPromiseRejectBlock
  ) {
    let fd = Darwin.socket(AF_INET, SOCK_STREAM, IPPROTO_TCP)
    if fd < 0 {
      reject("SOCKET_ERROR", "Failed to create socket (\(errno))", nil)
      return
    }

    var reuse: Int32 = 1
    setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &reuse, socklen_t(MemoryLayout<Int32>.size))
    setNoSigPipe(fd)

    var addr = sockaddr_in()
    addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    addr.sin_family = sa_family_t(AF_INET)
    addr.sin_port = in_port_t(port).bigEndian
    addr.sin_addr = in_addr(s_addr: INADDR_ANY.bigEndian)

    let bindResult = withUnsafePointer(to: &addr) {
      $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
        Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
      }
    }

    if bindResult != 0 {
      let err = errno
      Darwin.close(fd)
      reject("BIND_ERROR", "Failed to bind port \(port) (\(err))", nil)
      return
    }

    if Darwin.listen(fd, 64) != 0 {
      let err = errno
      Darwin.close(fd)
      reject("LISTEN_ERROR", "Failed to listen on port \(port) (\(err))", nil)
      return
    }

    lock.lock()
    let serverId = nextServerId
    nextServerId += 1
    servers[serverId] = fd
    lock.unlock()

    DispatchQueue.global(qos: .userInitiated).async { [weak self] in
      self?.acceptLoop(listenFd: fd, serverId: serverId)
    }

    resolve(serverId)
  }

  private func acceptLoop(listenFd: Int32, serverId: Int) {
    while true {
      var clientAddr = sockaddr_in()
      var addrLen = socklen_t(MemoryLayout<sockaddr_in>.size)
      let clientFd = withUnsafeMutablePointer(to: &clientAddr) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
          Darwin.accept(listenFd, $0, &addrLen)
        }
      }

      if clientFd < 0 {
        lock.lock()
        let active = servers[serverId] == listenFd
        lock.unlock()
        if !active { break }
        if errno == EINTR { continue }
        break
      }

      setNoSigPipe(clientFd)

      var ipBuf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
      var rawAddr = clientAddr.sin_addr
      inet_ntop(AF_INET, &rawAddr, &ipBuf, socklen_t(INET_ADDRSTRLEN))
      let remoteAddress = String(cString: ipBuf)
      let remotePort = Int(UInt16(bigEndian: clientAddr.sin_port))

      lock.lock()
      let socketId = nextSocketId
      nextSocketId += 1
      let state = SocketState(
        socketId: socketId,
        serverId: serverId,
        fd: clientFd,
        remoteAddress: remoteAddress,
        remotePort: remotePort
      )
      sockets[socketId] = state
      lock.unlock()

      emit("tcpConnection", body: [
        "serverId": serverId,
        "socketId": socketId,
        "remoteAddress": remoteAddress,
        "remotePort": remotePort,
      ])

      DispatchQueue.global(qos: .userInitiated).async { [weak self] in
        self?.readLoop(socketId: socketId)
      }
    }
  }

  private func readLoop(socketId: Int) {
    var buffer = [UInt8](repeating: 0, count: 16384)
    while true {
      lock.lock()
      let state = sockets[socketId]
      lock.unlock()
      guard let state = state else { break }

      let bytesRead = buffer.withUnsafeMutableBytes { ptr in
        Darwin.recv(state.fd, ptr.baseAddress, ptr.count, 0)
      }

      if bytesRead > 0 {
        let data = Data(bytes: buffer, count: bytesRead)
        emit("tcpData", body: [
          "socketId": socketId,
          "data": data.base64EncodedString(),
        ])
      } else if bytesRead == 0 {
        closeSocketInternal(socketId: socketId, emitClose: true)
        break
      } else {
        if errno == EINTR { continue }
        state.writeLock.lock()
        let wasClosed = state.closed
        state.writeLock.unlock()
        if !wasClosed {
          emit("tcpError", body: [
            "socketId": socketId,
            "error": "recv failed (\(errno))",
          ])
        }
        closeSocketInternal(socketId: socketId, emitClose: true)
        break
      }
    }
  }

  private func sendAll(_ state: SocketState, data: Data) -> Bool {
    state.writeLock.lock()
    defer { state.writeLock.unlock() }
    if state.closed { return false }

    return data.withUnsafeBytes { rawBuf -> Bool in
      guard let base = rawBuf.baseAddress else { return true }
      var totalSent = 0
      let total = rawBuf.count
      while totalSent < total {
        let sent = Darwin.send(state.fd, base.advanced(by: totalSent), total - totalSent, 0)
        if sent < 0 {
          if errno == EINTR { continue }
          return false
        }
        if sent == 0 { return false }
        totalSent += sent
      }
      return true
    }
  }

  private func closeSocketInternal(socketId: Int, emitClose: Bool) {
    lock.lock()
    if mjpegSocketId == socketId {
      mjpegSocketId = -1
    }
    guard let state = sockets.removeValue(forKey: socketId) else {
      lock.unlock()
      return
    }
    lock.unlock()

    state.writeLock.lock()
    if !state.closed {
      state.closed = true
      Darwin.shutdown(state.fd, SHUT_RDWR)
      Darwin.close(state.fd)
    }
    state.writeLock.unlock()

    if emitClose {
      emit("tcpClose", body: ["socketId": socketId])
    }
  }

  @objc func closeServer(
    _ serverId: NSInteger,
    resolver resolve: @escaping RCTPromiseResolveBlock,
    rejecter reject: @escaping RCTPromiseRejectBlock
  ) {
    lock.lock()
    let fd = servers.removeValue(forKey: Int(serverId))
    lock.unlock()
    if let fd = fd {
      Darwin.shutdown(fd, SHUT_RDWR)
      Darwin.close(fd)
    }
    resolve(nil)
  }

  @objc func connect(
    _ host: NSString,
    port: NSInteger,
    resolver resolve: @escaping RCTPromiseResolveBlock,
    rejecter reject: @escaping RCTPromiseRejectBlock
  ) {
    let hostStr = host as String
    let portStr = String(port)
    DispatchQueue.global(qos: .userInitiated).async { [weak self] in
      guard let self = self else { return }
      var hints = addrinfo()
      hints.ai_family = AF_INET
      hints.ai_socktype = SOCK_STREAM

      var res: UnsafeMutablePointer<addrinfo>?
      let status = getaddrinfo(hostStr, portStr, &hints, &res)
      guard status == 0, let info = res else {
        reject("CONNECT_ERROR", "Failed to resolve host \(hostStr)", nil)
        return
      }
      defer { freeaddrinfo(res) }

      let fd = Darwin.socket(info.pointee.ai_family, info.pointee.ai_socktype, info.pointee.ai_protocol)
      if fd < 0 {
        reject("SOCKET_ERROR", "Failed to create client socket (\(errno))", nil)
        return
      }
      self.setNoSigPipe(fd)

      if Darwin.connect(fd, info.pointee.ai_addr, info.pointee.ai_addrlen) != 0 {
        let err = errno
        Darwin.close(fd)
        reject("CONNECT_ERROR", "Failed to connect to \(hostStr):\(port) (\(err))", nil)
        return
      }

      self.lock.lock()
      let socketId = self.nextSocketId
      self.nextSocketId += 1
      let state = SocketState(socketId: socketId, serverId: 0, fd: fd, remoteAddress: hostStr, remotePort: Int(port))
      self.sockets[socketId] = state
      self.lock.unlock()

      DispatchQueue.global(qos: .userInitiated).async { [weak self] in
        self?.readLoop(socketId: socketId)
      }

      resolve(socketId)
    }
  }

  @objc func send(
    _ socketId: NSInteger,
    base64: NSString,
    resolver resolve: @escaping RCTPromiseResolveBlock,
    rejecter reject: @escaping RCTPromiseRejectBlock
  ) {
    lock.lock()
    let state = sockets[Int(socketId)]
    lock.unlock()
    guard let state = state else {
      reject("SOCKET_NOT_FOUND", "Socket \(socketId) not found", nil)
      return
    }
    guard let data = Data(base64Encoded: base64 as String) else {
      reject("INVALID_BASE64", "Invalid base64 payload", nil)
      return
    }
    if !data.isEmpty && !sendAll(state, data: data) {
      reject("SEND_FAILED", "Failed to send data", nil)
      return
    }
    resolve(nil)
  }

  @objc func close(
    _ socketId: NSInteger,
    resolver resolve: @escaping RCTPromiseResolveBlock,
    rejecter reject: @escaping RCTPromiseRejectBlock
  ) {
    closeSocketInternal(socketId: Int(socketId), emitClose: false)
    resolve(nil)
  }

  @objc func startMjpegStream(
    _ socketId: NSInteger,
    intervalMs: NSInteger,
    quality: NSInteger,
    maxDimension: NSInteger,
    resolver resolve: @escaping RCTPromiseResolveBlock,
    rejecter reject: @escaping RCTPromiseRejectBlock
  ) {
    let sid = Int(socketId)
    let interval = max(Int(intervalMs), 33)
    let q = min(max(Int(quality), 1), 100)
    let maxDim = maxDimension > 0 ? Int(maxDimension) : 1080

    lock.lock()
    let state = sockets[sid]
    let oldMjpeg = mjpegSocketId
    if state != nil {
      mjpegSocketId = sid
    }
    lock.unlock()

    if oldMjpeg >= 0 && oldMjpeg != sid {
      closeSocketInternal(socketId: oldMjpeg, emitClose: true)
    }

    guard let streamState = state else {
      reject("SOCKET_NOT_FOUND", "Socket \(sid) not found", nil)
      return
    }

    DispatchQueue.global(qos: .userInitiated).async { [weak self] in
      guard let self = self else { return }
      while true {
        self.lock.lock()
        let active = self.mjpegSocketId == sid
        self.lock.unlock()
        if !active { break }

        let start = DispatchTime.now()
        if let jpeg = ScreenCaptureHelper.captureImageData(format: "jpeg", quality: q, maxDimension: maxDim) {
          let header = "--freekiosk-frame\r\nContent-Type: image/jpeg\r\nContent-Length: \(jpeg.count)\r\n\r\n"
          var packet = Data(header.utf8)
          packet.append(jpeg)
          packet.append(Data("\r\n".utf8))
          if !self.sendAll(streamState, data: packet) {
            break
          }
        }

        let elapsedMs = Int((DispatchTime.now().uptimeNanoseconds - start.uptimeNanoseconds) / 1_000_000)
        let sleepMs = max(interval - elapsedMs, 10)
        Thread.sleep(forTimeInterval: Double(sleepMs) / 1000.0)
      }

      self.closeSocketInternal(socketId: sid, emitClose: true)
    }

    resolve(nil)
  }

  @objc func stopMjpegStream(
    _ resolve: @escaping RCTPromiseResolveBlock,
    rejecter reject: @escaping RCTPromiseRejectBlock
  ) {
    lock.lock()
    let sid = mjpegSocketId
    mjpegSocketId = -1
    lock.unlock()
    if sid >= 0 {
      closeSocketInternal(socketId: sid, emitClose: true)
    }
    resolve(nil)
  }
}
