import Foundation
import CryptoKit
import vmnet
setvbuf(stdout, nil, _IOLBF, 0)
let A = CommandLine.arguments
func die(_ s: String) -> Never { print("FAIL \(s)"); exit(1) }
func ip(_ s: String) -> [UInt8] { s.split(separator: ".").map { UInt8($0)! } }
typealias P = UnsafeMutablePointer<UInt8>
let KEY = SymmetricKey(data: Data(repeating: 7, count: 32))

nonisolated(unsafe) var keepQ: [DispatchQueue] = []
func Q(_ l: String) -> DispatchQueue { let q = DispatchQueue(label: l, qos: .userInteractive); keepQ.append(q); return q }
// ---- vmnet helpers
func startIf(_ net: vmnet_network_ref, tso: Bool) -> (interface_ref, Int, Int, Int) {
  let d = xpc_dictionary_create(nil, nil, 0)
  xpc_dictionary_set_bool(d, vmnet_allocate_mac_address_key, true)
  if tso { xpc_dictionary_set_bool(d, vmnet_enable_tso_key, true) }
  let sem = DispatchSemaphore(value: 0); var st = vmnet_return_t.VMNET_FAILURE
  var mp = 0, rm = 0, wm = 0
  guard let i = vmnet_interface_start_with_network(net, d, Q("s"), { s, p in
    st = s
    if let p { mp = Int(xpc_dictionary_get_uint64(p, vmnet_max_packet_size_key))
      rm = Int(xpc_dictionary_get_uint64(p, vmnet_read_max_packets_key)); wm = Int(xpc_dictionary_get_uint64(p, vmnet_write_max_packets_key)) }
    sem.signal() }) else { die("start nil") }
  sem.wait(); guard st == .VMNET_SUCCESS else { die("start \(st.rawValue)") }
  return (i, mp, max(1, rm), max(1, wm))
}
func load(_ f: String) -> vmnet_network_ref {
  let b = try! Data(contentsOf: URL(fileURLWithPath: f)); let d = xpc_dictionary_create(nil, nil, 0)
  b.withUnsafeBytes { xpc_dictionary_set_data(d, "networkSerialization", $0.baseAddress!, b.count) }
  var s = vmnet_return_t.VMNET_SUCCESS
  guard let n = vmnet_network_create_with_serialization(d, &s) else { die("deserialize \(s.rawValue)") }
  return n
}
func stopIf(_ i: interface_ref) { let s = DispatchSemaphore(value: 0)
  if vmnet_stop_interface(i, Q("x"), { _ in s.signal() }) == .VMNET_SUCCESS { _ = s.wait(timeout: .now() + 5) } }
func rel(_ p: OpaquePointer) { Unmanaged<AnyObject>.fromOpaque(UnsafeRawPointer(p)).release() }
final class Ring { // batch buffers
  let n: Int, sz: Int; let mem: P; let iov: UnsafeMutablePointer<iovec>; let d: UnsafeMutablePointer<vmpktdesc>
  init(_ n: Int, _ sz: Int) { self.n = n; self.sz = sz; mem = .allocate(capacity: n*sz); iov = .allocate(capacity: n); d = .allocate(capacity: n)
    for i in 0..<n { iov[i] = iovec(iov_base: mem + i*sz, iov_len: sz) } }
  func buf(_ i: Int) -> P { mem + i*sz }
  func arm(_ i: Int, _ len: Int) { iov[i].iov_len = len; d[i] = vmpktdesc(vm_pkt_size: len, vm_pkt_iov: iov + i, vm_pkt_iovcnt: 1, vm_flags: 0) }
}
struct MsgX { var name: UnsafeMutableRawPointer? = nil; var nl: UInt32 = 0; var iov: UnsafeMutablePointer<iovec>? = nil; var il: Int32 = 1; var ctl: UnsafeMutableRawPointer? = nil; var cl: UInt32 = 0; var fl: Int32 = 0; var dl: Int = 0 }
typealias XF = @convention(c) (Int32, UnsafeMutableRawPointer, UInt32, Int32) -> Int
let sendx = unsafeBitCast(dlsym(UnsafeMutableRawPointer(bitPattern: -2), "sendmsg_x")!, to: XF.self)
let recvx = unsafeBitCast(dlsym(UnsafeMutableRawPointer(bitPattern: -2), "recvmsg_x")!, to: XF.self)
let BATCH = ProcessInfo.processInfo.environment["BATCH"] == "1"
final class XR { let n = 64, sz = 9300; let mem: P; let iov: UnsafeMutablePointer<iovec>; let m: UnsafeMutablePointer<MsgX>; var k = 0
  init() { mem = .allocate(capacity: 64*9300); iov = .allocate(capacity: 64); m = .allocate(capacity: 64); for i in 0..<64 { arm(i, 9300) } }
  func buf(_ i: Int) -> P { mem + i*sz }
  func arm(_ i: Int, _ l: Int) { iov[i] = iovec(iov_base: mem + i*sz, iov_len: l); m[i] = MsgX(); m[i].iov = iov + i; m[i].dl = l } }
let quit = DispatchSemaphore(value: 0)
signal(SIGTERM, SIG_IGN); signal(SIGINT, SIG_IGN)
let ss = [SIGTERM, SIGINT].map { s -> DispatchSourceSignal in let x = DispatchSource.makeSignalSource(signal: s, queue: .global()); x.setEventHandler { quit.signal() }; x.resume(); return x }

func csumFix(_ c: P, _ old: P, _ new: [UInt8]) { // RFC1624, 4-byte field
  var s = UInt32(~(UInt16(c[0]) << 8 | UInt16(c[1])))
  for k in [0, 2] { s += UInt32(~(UInt16(old[k]) << 8 | UInt16(old[k+1]))); s += UInt32(UInt16(new[k]) << 8 | UInt16(new[k+1])) }
  while s >> 16 != 0 { s = (s & 0xffff) + (s >> 16) }
  let r = ~UInt16(s); c[0] = UInt8(r >> 8); c[1] = UInt8(r & 255)
}
func rewrite(_ f: P, _ len: Int, src: [UInt8], dst: [UInt8]) {
  let h = f + 14; let ihl = Int(h[0] & 15) * 4
  let first = (h[6] & 0x1f) == 0 && h[7] == 0
  let l4: P? = !first ? nil : (h[9] == 6 ? h + ihl + 16 : (h[9] == 17 ? h + ihl + 6 : nil))
  for (o, v) in [(12, src), (16, dst)] {
    csumFix(h + 10, h + o, v); if let l4 { csumFix(l4, h + o, v) }
    for k in 0..<4 { h[o+k] = v[k] } }
}
func arpReply(_ f: P, mac: [UInt8]) { // in place
  for k in 0..<6 { f[k] = f[6+k]; f[6+k] = mac[k] }
  f[21] = 2
  var t = [UInt8](repeating: 0, count: 4); for k in 0..<4 { t[k] = f[38+k] }
  for k in 0..<6 { f[32+k] = f[22+k] }; for k in 0..<4 { f[38+k] = f[28+k] }
  for k in 0..<6 { f[22+k] = mac[k] }; for k in 0..<4 { f[28+k] = t[k] }
}
func eq(_ p: P, _ v: [UInt8]) -> Bool { for k in 0..<v.count where p[k] != v[k] { return false }; return true }

switch A[1] {
case "owner":
  var nets: [vmnet_network_ref] = [], ifs: [interface_ref] = []
  for (i, base) in [A[2], A[3]].enumerated() {
    var s = vmnet_return_t.VMNET_SUCCESS
    let c = vmnet_network_configuration_create(.VMNET_SHARED_MODE, &s)!
    var a = in_addr(), m = in_addr(); inet_aton(base, &a); inet_aton("255.255.255.0", &m)
    guard vmnet_network_configuration_set_ipv4_subnet(c, &a, &m) == .VMNET_SUCCESS else { die("subnet") }
    if let mtu = UInt32(A[5]) { print("set_mtu", mtu, vmnet_network_configuration_set_mtu(c, mtu).rawValue) }
    vmnet_network_configuration_disable_dhcp(c); vmnet_network_configuration_disable_dns_proxy(c)
    guard let n = vmnet_network_create(c, &s) else { die("create \(s.rawValue)") }
    rel(c); nets.append(n); ifs.append(startIf(n, tso: false).0)
    let ser = vmnet_network_copy_serialization(n, &s)!; let v = xpc_dictionary_get_value(ser, "networkSerialization")!
    try! Data(bytes: xpc_data_get_bytes_ptr(v)!, count: xpc_data_get_length(v)).write(to: URL(fileURLWithPath: A[4] + "/net\(i).blob"))
  }
  print("OWNER_READY"); quit.wait(); ifs.forEach(stopIf); nets.forEach(rel); print("OWNER_RELEASED")

case "tap": // tap blob localPort remotePort hostIP fakeIP crypto(aes|cha|none) chunk tso
  let host = ip(A[5]), fake = ip(A[6]), crypto = A[7], chunk = Int(A[8])!, tso = A[9] == "1"
  var echo = fake; echo[3] = 51
  let fmac: [UInt8] = [2, 0x99, 0, 0, fake[2], 50], emac: [UInt8] = [2, 0x99, 0, 0, fake[2], 51]
  let net = load(A[2]); let (ifc, mp, rmax, wmax) = startIf(net, tso: tso)
  print("TAP_READY maxpkt=\(mp) readbatch=\(rmax) writebatch=\(wmax)")
  let fd = socket(AF_INET, SOCK_DGRAM, 0); var sz: Int32 = 8_000_000 - 1_000_000
  setsockopt(fd, SOL_SOCKET, SO_RCVBUF, &sz, 4); setsockopt(fd, SOL_SOCKET, SO_SNDBUF, &sz, 4)
  func sa(_ p: String) -> sockaddr_in { var a = sockaddr_in(); a.sin_family = 2; a.sin_port = in_port_t(p)!.bigEndian; a.sin_addr.s_addr = inet_addr("127.0.0.1"); return a }
  var l = sa(A[3]), r = sa(A[4])
  _ = withUnsafePointer(to: &l) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, 16) } }
  _ = withUnsafePointer(to: &r) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, 16) } }
  var hostMac = [UInt8](repeating: 0xff, count: 6)
  var seq: UInt64 = UInt64(A[3])! << 48; var tx = 0, rx = 0, own = 0, foreign = 0, lost = 0, serr = 0, reads = 0
  let rd = Ring(rmax, max(mp, 2048) + 64); let out = P.allocate(capacity: 70000)
  let q = DispatchQueue(label: "rd", qos: .userInteractive)
  let one = Ring(1, 2048); let sx = XR()
  func flushX() { var o = 0; while o < sx.k { let r = sendx(fd, sx.m + o, UInt32(sx.k - o), 0); if r > 0 { o += r } else { serr += 1; if errno == ENOBUFS || errno == EAGAIN { usleep(20) } else if errno != ECONNREFUSED { break } } }; sx.k = 0 }
  func drain() {
    while true {
      for i in 0..<rmax { rd.arm(i, rd.sz) }
      var cnt = Int32(rmax)
      guard vmnet_read(ifc, rd.d, &cnt) == .VMNET_SUCCESS, cnt > 0 else { return }
      reads += 1; defer { if BATCH { flushX() } }
      for i in 0..<Int(cnt) {
        let f = rd.buf(i), len = rd.d[i].vm_pkt_size
        if eq(f + 6, fmac) || eq(f + 6, emac) { own += 1; continue }
        if f[12] == 8 && f[13] == 6 && f[21] == 1 {
          let t = eq(f + 38, fake) ? fmac : (eq(f + 38, echo) ? emac : [])
          if t.isEmpty { continue }
          if eq(f + 28, host) { hostMac = (0..<6).map { f[6 + $0] } }
          memcpy(one.buf(0), f, 60); arpReply(one.buf(0), mac: t); one.arm(0, 60); var c: Int32 = 1; vmnet_write(ifc, one.d, &c); continue
        }
        if f[12] == 8 && f[13] == 6 && f[21] == 2 && eq(f + 28, host) { hostMac = (0..<6).map { f[22 + $0] }; continue }
        guard f[12] == 8 && f[13] == 0 else { continue }
        if eq(f, emac), f[23] == 1, f[34] == 8 { // local echo responder for guest sim
          foreign += 1
          memcpy(one.buf(0), f, len); let o = one.buf(0)
          for k in 0..<6 { o[k] = f[6+k]; o[6+k] = emac[k] }; for k in 0..<4 { o[26+k] = f[30+k]; o[30+k] = f[26+k] }
          o[34] = 0; let c = (UInt32(o[36]) << 8 | UInt32(o[37])) + 0x0800; let cc = (c & 0xffff) + (c >> 16); o[36] = UInt8(cc >> 8); o[37] = UInt8(cc & 255)
          one.arm(0, len); var n: Int32 = 1; vmnet_write(ifc, one.d, &n); continue
        }
        guard eq(f, fmac) else { continue }
        // header: seq(8) idx(1) cnt(1); payload = ciphertext+tag
        seq += 1; var total = len
        var s = seq; memcpy(out, &s, 8)
        if crypto == "none" { memcpy(out + 10, f, len) } else {
          var nb = [UInt8](repeating: 0, count: 12); withUnsafeBytes(of: &s) { for k in 0..<8 { nb[k] = $0[k] } }
          let pt = UnsafeRawBufferPointer(start: f, count: len)
          if crypto == "aes" { let b = try! AES.GCM.seal(pt, using: KEY, nonce: AES.GCM.Nonce(data: nb)); b.ciphertext.copyBytes(to: out + 10, count: len); b.tag.copyBytes(to: out + 10 + len, count: 16) }
          else { let b = try! ChaChaPoly.seal(pt, using: KEY, nonce: ChaChaPoly.Nonce(data: nb)); b.ciphertext.copyBytes(to: out + 10, count: len); b.tag.copyBytes(to: out + 10 + len, count: 16) }
          total += 16 }
        let parts = (total + chunk - 1) / chunk; var off = 0
        var hd = [UInt8](repeating: 0, count: 10); memcpy(&hd, out, 8); hd[9] = UInt8(parts)
        for p in 0..<parts { let n = min(chunk, total - off); hd[8] = UInt8(p)
          if BATCH { memcpy(sx.buf(sx.k), hd, 10); memcpy(sx.buf(sx.k) + 10, out + off + 10, n); sx.arm(sx.k, n + 10); sx.k += 1; if sx.k == 64 { flushX() }; off += n; continue }
          memcpy(out + off, hd, 10) // overwrite already-sent bytes; ok since off>=10 after first
          while send(fd, out + off, n + 10, 0) < 0 { if errno == ENOBUFS { serr += 1; usleep(20); continue }; serr += 1; break }
          off += n }
        tx += 1
      } } }
  vmnet_interface_set_event_callback(ifc, .VMNET_INTERFACE_PACKETS_AVAILABLE, q) { _, _ in drain() }
  let t = Thread {
    let wr = Ring(max(1, min(wmax, 64)), 70000); let rxr = XR(); var ri = 0, rc = 0; var pkt = P.allocate(capacity: 70000); let asm = P.allocate(capacity: 70000)
    var cur: UInt64 = 0, have = 0, alen = 0, k = 0
    nonisolated(unsafe) let port = ifc
    func flush() { if k > 0 { var c = Int32(k); let s = vmnet_write(port, wr.d, &c); if s != .VMNET_SUCCESS || Int(c) != k { lost += k - Int(c) }; k = 0 } }
    while true {
      var n = 0
      if BATCH {
        if ri == rc { if k > 0 { flush() }; for i in 0..<64 { rxr.arm(i, 9300) }; let r = recvx(fd, rxr.m, 64, 0); if r <= 0 { continue }; rc = r; ri = 0; if r == 1 { } }
        pkt = rxr.buf(ri); n = rxr.m[ri].dl; ri += 1
      } else { n = recv(fd, pkt, 70000, k > 0 ? MSG_DONTWAIT : 0) }
      if n < 0 { if k > 0 { flush(); continue }; if errno == ECONNREFUSED { continue }; n = recv(fd, pkt, 70000, 0); if n < 0 { continue } }
      if n < 10 { continue }
      var s: UInt64 = 0; memcpy(&s, pkt, 8); let idx = Int(pkt[8]), parts = Int(pkt[9])
      if idx == 0 { if have != 0 { lost += 1 }; cur = s; have = 0; alen = 0 }
      if s != cur || idx != have { if have != 0 || idx != 0 { lost += 1 }; have = 0; continue }
      memcpy(asm + alen, pkt + 10, n - 10); alen += n - 10; have += 1
      if have < parts { continue }
      have = 0
      let o = wr.buf(k); var len = alen
      if crypto == "none" { memcpy(o, asm, alen) } else {
        len -= 16; var nb = [UInt8](repeating: 0, count: 12); withUnsafeBytes(of: &s) { for k in 0..<8 { nb[k] = $0[k] } }
        let ct = UnsafeRawBufferPointer(start: asm, count: len), tg = UnsafeRawBufferPointer(start: asm + len, count: 16)
        let d: Data? = crypto == "aes" ? (try? AES.GCM.open(.init(nonce: .init(data: nb), ciphertext: ct, tag: tg), using: KEY)) : (try? ChaChaPoly.open(.init(nonce: .init(data: nb), ciphertext: ct, tag: tg), using: KEY))
        guard let d else { lost += 1; continue }; d.copyBytes(to: o, count: len) }
      if hostMac[0] == 0xff && hostMac[1] == 0xff { // learn host MAC via ARP probe
        var a = [UInt8](repeating: 0, count: 60); for i in 0..<6 { a[i] = 0xff; a[6+i] = fmac[i]; a[22+i] = fmac[i] }
        a[12] = 8; a[13] = 6; a[15] = 1; a[16] = 8; a[18] = 6; a[19] = 4; a[21] = 1; for i in 0..<4 { a[28+i] = fake[i]; a[38+i] = host[i] }
        let w = Ring(1, 60); memcpy(w.buf(0), a, 60); w.arm(0, 60); var c: Int32 = 1; vmnet_write(ifc, w.d, &c)
      }
      for i in 0..<6 { o[i] = hostMac[i]; o[6+i] = fmac[i] }
      rewrite(o, len, src: fake, dst: host); wr.arm(k, len); k += 1; rx += 1
      if k == wr.n { flush() }
    } }
  t.qualityOfService = .userInteractive; t.start()
  quit.wait()
  var ru = rusage(); getrusage(RUSAGE_SELF, &ru)
  let cpu = Double(ru.ru_utime.tv_sec + ru.ru_stime.tv_sec) + Double(ru.ru_utime.tv_usec + ru.ru_stime.tv_usec) / 1e6
  print("TAP_STATS tx=\(tx) rx=\(rx) lost=\(lost) sendretry=\(serr) reads=\(reads) ownframes=\(own) guestecho=\(foreign) cpu_s=\(cpu)")
  stopIf(ifc); rel(net)

case "guest": // guest blob srcIP dstIP : simulated VM port in its own process
  let net = load(A[2]); let (ifc, mp, rmax, _) = startIf(net, tso: false); let me = ip(A[3]), to = ip(A[4]); let mac: [UInt8] = [2, 0x77, 0, 0, 0, me[3]]
  let rd = Ring(rmax, mp + 64), w = Ring(1, 2048); var dst: [UInt8]? = nil; var got = 0; let sem = DispatchSemaphore(value: 0); var dup = 0
  vmnet_interface_set_event_callback(ifc, .VMNET_INTERFACE_PACKETS_AVAILABLE, Q("g")) { _, _ in
    while true { for i in 0..<rmax { rd.arm(i, rd.sz) }; var c = Int32(rmax)
      guard vmnet_read(ifc, rd.d, &c) == .VMNET_SUCCESS, c > 0 else { return }
      for i in 0..<Int(c) { let f = rd.buf(i); guard eq(f, mac) else { continue }
        if f[13] == 6, f[21] == 2, eq(f + 28, to) { if dst != nil { dup += 1 } else { dst = (0..<6).map { f[22+$0] }; sem.signal() } }
        else if f[13] == 0, f[23] == 1, f[34] == 0 { got += 1; sem.signal() } } } }
  var a = [UInt8](repeating: 0, count: 60); for i in 0..<6 { a[i] = 0xff; a[6+i] = mac[i]; a[22+i] = mac[i] }
  a[12] = 8; a[13] = 6; a[15] = 1; a[16] = 8; a[18] = 6; a[19] = 4; a[21] = 1; for i in 0..<4 { a[28+i] = me[i]; a[38+i] = to[i] }
  func put(_ b: [UInt8]) { memcpy(w.buf(0), b, b.count); w.arm(0, b.count); var c: Int32 = 1; vmnet_write(ifc, w.d, &c) }
  put(a); guard sem.wait(timeout: .now() + 2) == .success, let dst else { print("GUEST_ARP_TIMEOUT"); stopIf(ifc); exit(1) }
  print("GUEST_ARP_OK", dst.map { String(format: "%02x", $0) }.joined(separator: ":"))
  func ck(_ b: ArraySlice<UInt8>) -> UInt16 { var s: UInt32 = 0; var i = b.startIndex; while i < b.endIndex { s += UInt32(b[i]) << 8 | (i + 1 < b.endIndex ? UInt32(b[i+1]) : 0); i += 2 }; while s >> 16 != 0 { s = (s & 0xffff) + (s >> 16) }; return ~UInt16(s) }
  let t0 = DispatchTime.now().uptimeNanoseconds; let N = 1000
  for _ in 0..<N { var p = [UInt8](repeating: 0, count: 98); for i in 0..<6 { p[i] = dst[i]; p[6+i] = mac[i] }; p[12] = 8
    p[14] = 0x45; p[17] = 84; p[22] = 64; p[23] = 1; for i in 0..<4 { p[26+i] = me[i]; p[30+i] = to[i] }
    let c = ck(p[14..<34]); p[24] = UInt8(c >> 8); p[25] = UInt8(c & 255); p[34] = 8; let d = ck(p[34..<98]); p[36] = UInt8(d >> 8); p[37] = UInt8(d & 255)
    put(p); _ = sem.wait(timeout: .now() + 0.5) }
  let us = Double(DispatchTime.now().uptimeNanoseconds - t0) / 1000 / Double(N)
  print("GUEST_PING got=\(got)/\(N) avg_rtt_us=\(Int(us)) arpdup=\(dup)"); stopIf(ifc); rel(net)

case "gw": // gw blob me gw tcpport : ARP + ICMP to gw, ICMP to 1.1.1.1 and DNS to 1.1.1.1 through NAT, TCP SYN to gw
  let net = load(A[2]); let (ifc, mp, rmax, _) = startIf(net, tso: false); let me = ip(A[3]), gw = ip(A[4]); let mac: [UInt8] = [2, 0x77, 0, 0, 1, me[3]]
  let rd = Ring(rmax, mp + 64), w = Ring(1, 2048); var gm: [UInt8]? = nil; let sem = DispatchSemaphore(value: 0); var res: [String] = []
  vmnet_interface_set_event_callback(ifc, .VMNET_INTERFACE_PACKETS_AVAILABLE, Q("gw")) { _, _ in
    while true { for i in 0..<rmax { rd.arm(i, rd.sz) }; var c = Int32(rmax)
      guard vmnet_read(ifc, rd.d, &c) == .VMNET_SUCCESS, c > 0 else { return }
      for i in 0..<Int(c) { let f = rd.buf(i); guard eq(f, mac) else { continue }
        if f[13] == 6, f[21] == 2, eq(f + 28, gw), gm == nil { gm = (0..<6).map { f[22+$0] }; sem.signal(); continue }
        guard f[13] == 0 else { continue }
        let from = (0..<4).map { String(f[26+$0]) }.joined(separator: ".")
        if f[23] == 1 { res.append("ICMP type=\(f[34]) from \(from)") }
        if f[23] == 17 { res.append("UDP sport=\(Int(f[34])<<8|Int(f[35])) from \(from) len=\(Int(f[38])<<8|Int(f[39]))") }
        if f[23] == 6 { res.append("TCP flags=\(String(f[47], radix: 16)) (12=SYN-ACK) from \(from)") } } } }
  func ck(_ b: [UInt8]) -> UInt16 { var s: UInt32 = 0; var i = 0; while i < b.count { s += UInt32(b[i]) << 8 | (i + 1 < b.count ? UInt32(b[i+1]) : 0); i += 2 }; while s >> 16 != 0 { s = (s & 0xffff) + (s >> 16) }; return ~UInt16(s) }
  func put(_ b: [UInt8]) { memcpy(w.buf(0), b, b.count); w.arm(0, b.count); var c: Int32 = 1; vmnet_write(ifc, w.d, &c) }
  func ipkt(_ proto: UInt8, _ to: [UInt8], _ pl: [UInt8]) { var pl = pl; let L = 20 + pl.count
    var h: [UInt8] = [0x45, 0, UInt8(L >> 8), UInt8(L & 255), 0, 0, 0, 0, 64, proto, 0, 0] + me + to; let c = ck(h); h[10] = UInt8(c >> 8); h[11] = UInt8(c & 255)
    if proto != 17 { let q = proto == 1 ? ck(pl) : ck(me + to + [0, proto, UInt8(pl.count >> 8), UInt8(pl.count & 255)] + pl); let o = proto == 1 ? 2 : 16; pl[o] = UInt8(q >> 8); pl[o+1] = UInt8(q & 255) }
    put(gm! + mac + [8, 0] + h + pl) }
  put([255,255,255,255,255,255] + mac + [8,6,0,1,8,0,6,4,0,1] + mac + me + [0,0,0,0,0,0] + gw + [UInt8](repeating: 0, count: 18))
  guard sem.wait(timeout: .now() + 2) == .success else { print("GW_ARP_TIMEOUT"); stopIf(ifc); exit(1) }
  print("GW_ARP_OK")
  let ping: [UInt8] = [8,0,0,0,1,1,0,1] + [UInt8](repeating: 9, count: 32), port = UInt16(A[5])!
  let dns: [UInt8] = [0,7,1,0,0,1,0,0,0,0,0,0,5] + Array("apple".utf8) + [3] + Array("com".utf8) + [0,0,1,0,1]
  let ul = 8 + dns.count
  for _ in 0..<2 { ipkt(1, gw, ping); ipkt(1, [1,1,1,1], ping); ipkt(17, [1,1,1,1], [0xC0,0x01,0,53,0,UInt8(ul),0,0] + dns)
    ipkt(6, gw, [0xC0,0x02,UInt8(port >> 8),UInt8(port & 255),0,0,0,1,0,0,0,0,0x50,2,0xff,0xff,0,0,0,0]); usleep(700_000) }
  Set(res).sorted().forEach { print(" ", $0) }; stopIf(ifc); rel(net)

case "serve":
  let s = socket(AF_INET, SOCK_STREAM, 0); var o: Int32 = 1; setsockopt(s, SOL_SOCKET, SO_REUSEADDR, &o, 4)
  var a = sockaddr_in(); a.sin_family = 2; a.sin_port = in_port_t(A[3])!.bigEndian; a.sin_addr.s_addr = inet_addr(A[2])
  guard withUnsafePointer(to: &a, { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(s, $0, 16) } }) == 0 else { die("bind \(errno)") }
  listen(s, 8); print("SERVE_READY")
  while true { let c = accept(s, nil, nil); if c < 0 { continue }
    Thread { let b = P.allocate(capacity: 1 << 20); while read(c, b, 1 << 20) > 0 {}; close(c) }.start() }
case "send": // send ip port seconds streams
  signal(SIGPIPE, SIG_IGN)
  let end = Date().addingTimeInterval(Double(A[4])!); var tot = [Int](repeating: 0, count: Int(A[5])!); let g = DispatchGroup(); let lk = NSLock(); let t0 = Date()
  for i in 0..<tot.count { g.enter(); let t = Thread { defer { g.leave() }
    let c = socket(AF_INET, SOCK_STREAM, 0); var ct: Int32 = 3; setsockopt(c, IPPROTO_TCP, TCP_CONNECTIONTIMEOUT, &ct, 4); var a = sockaddr_in(); a.sin_family = 2; a.sin_port = in_port_t(A[3])!.bigEndian; a.sin_addr.s_addr = inet_addr(A[2])
    guard withUnsafePointer(to: &a, { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(c, $0, 16) } }) == 0 else { print("connect errno \(errno)"); return }
    let b = [UInt8](repeating: 1, count: 1 << 18); var n = 0; while Date() < end { let w = write(c, b, b.count); if w <= 0 { break }; n += w }
    var unsent: Int32 = 0; var ul = socklen_t(4); getsockopt(c, SOL_SOCKET, SO_NWRITE, &unsent, &ul); lk.withLock { tot[i] = n - Int(unsent) }; close(c) }; t.start() }
  g.wait(); print(String(format: "TCP %.2f Gbit/s streams=%d", Double(tot.reduce(0, +)) * 8 / Date().timeIntervalSince(t0) / 1e9, tot.count))
case "crypt":
  for (n, f) in [("AES-GCM", 0), ("ChaChaPoly", 1)] { for sz in [1514, 65000] { let d = Data(repeating: 1, count: sz); let N = sz > 2000 ? 20000 : 200000; let t = Date()
    for _ in 0..<N { if f == 0 { _ = try! AES.GCM.seal(d, using: KEY) } else { _ = try! ChaChaPoly.seal(d, using: KEY) } }
    let e = Date().timeIntervalSince(t); print(String(format: "%@ %d B: %.2f us/pkt %.1f Gbit/s/core", n, sz, e / Double(N) * 1e6, Double(N * sz) * 8 / e / 1e9)) } }
default: die("mode")
}
