import AppKit
import ScreenCaptureKit

struct Failure: LocalizedError {
    let errorDescription: String?
    init(_ s: String) { errorDescription = s }
}

let logURL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/ExtendMac.log")
let logQueue = DispatchQueue(label: "extendmac.log")
let logFile: FileHandle? = {
    FileManager.default.createFile(atPath: logURL.path, contents: nil)
    return try? FileHandle(forWritingTo: logURL)
}()
func log(_ s: String) {
    let line = "\(Date().formatted(date: .omitted, time: .standard)) \(s)\n"
    logQueue.async { logFile?.write(Data(line.utf8)) }
}

let port: UInt16 = 27321
let package = "br.extendmac"

// MARK: - adb

enum ADB {
    static let path: String? = [
        NSHomeDirectory() + "/Library/Android/sdk/platform-tools/adb",
        "/opt/homebrew/bin/adb", "/usr/local/bin/adb",
    ].first { FileManager.default.isExecutableFile(atPath: $0) }

    @discardableResult
    static func run(_ args: String...) -> (ok: Bool, out: String) {
        guard let path else { return (false, "adb não encontrado") }
        let p = Process(), pipe = Pipe()
        p.executableURL = URL(fileURLWithPath: path)
        p.arguments = args
        p.standardOutput = pipe; p.standardError = pipe
        do { try p.run() } catch { return (false, error.localizedDescription) }
        let d = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return (p.terminationStatus == 0, String(decoding: d, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines))
    }

    /// Aparelhos Android prontos, ligados por USB.
    static func usbDevices() -> [String] {
        run("devices", "-l").out.split(separator: "\n").compactMap { line in
            let f = line.split(separator: " ")
            guard f.count > 2, f[1] == "device", line.contains(" usb:") else { return nil }
            return String(f[0])
        }
    }
}

// MARK: - App

final class App: NSObject, NSApplicationDelegate {
    private let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
    private let statusLine = NSMenuItem(title: "Iniciando…", action: nil, keyEquivalent: "")
    private let adbQueue = DispatchQueue(label: "extendmac.adb")
    private let token = (0..<16).map { _ in String(format: "%02x", UInt8.random(in: 0...255)) }.joined()

    // Só na main thread:
    private var display: CGVirtualDisplay?
    private var displaySize = (0, 0)
    private var streamer: Streamer?
    private var clientFD: Int32 = -1
    private var generation = 0

    // Só na adbQueue:
    private var tablet: String?
    private var ignored: Set<String> = []

    func applicationDidFinishLaunching(_ n: Notification) {
        signal(SIGPIPE, SIG_IGN)
        item.button?.image = NSImage(systemSymbolName: "rectangle.on.rectangle", accessibilityDescription: "ExtendMac")
        let menu = NSMenu()
        menu.addItem(statusLine)
        menu.addItem(.separator())
        menu.addItem(withTitle: "Reconectar tablet", action: #selector(reconnect), keyEquivalent: "r").target = self
        menu.addItem(withTitle: "Posição e tamanho da tela…", action: #selector(openDisplays), keyEquivalent: "").target = self
        menu.addItem(.separator())
        menu.addItem(withTitle: "Sair", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        item.menu = menu

        guard CGPreflightScreenCaptureAccess() else {
            setStatus("Falta permitir Gravação de Tela")
            log("sem permissão de Gravação de Tela")
            CGRequestScreenCaptureAccess()
            waitForPermission()
            return
        }
        begin()
    }

    private func waitForPermission() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
            if CGPreflightScreenCaptureAccess() { log("permissão concedida"); self.begin() } else { self.waitForPermission() }
        }
    }

    private func begin() {
        do { try listen() } catch {
            setStatus(error.localizedDescription); log(error.localizedDescription)
            return
        }
        setStatus("Procurando tablet…")
        pollTablet()
    }

    func applicationWillTerminate(_ n: Notification) { dropClient(); display = nil }

    private func setStatus(_ s: String) { DispatchQueue.main.async { self.statusLine.title = s } }

    @objc private func openDisplays() {
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.Displays-Settings.extension")!)
    }

    @objc private func reconnect() {
        dropClient()
        adbQueue.async { self.tablet = nil; self.ignored = []; self.checkTablet() }
    }

    // MARK: tablet

    private func pollTablet() {
        adbQueue.async {
            self.checkTablet()
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) { self.pollTablet() }
        }
    }

    private func checkTablet() {
        guard ADB.path != nil else { setStatus("adb não encontrado"); return }
        let devices = ADB.usbDevices()
        ignored.formIntersection(devices)
        if let t = tablet {
            if devices.contains(t) { return }
            tablet = nil
            log("tablet desconectado")
            setStatus("Conecte o tablet no USB")
            return
        }
        for d in devices where !ignored.contains(d) {
            // Não mexe em celulares plugados para desenvolvimento.
            guard ADB.run("-s", d, "shell", "getprop", "ro.build.characteristics").out.contains("tablet") else {
                ignored.insert(d); continue
            }
            if prepare(d) { tablet = d } else { ignored.insert(d) }
            return
        }
        if devices.isEmpty { setStatus("Conecte o tablet no USB") }
    }

    private func prepare(_ d: String) -> Bool {
        if !ADB.run("-s", d, "shell", "pm", "path", package).ok {
            setStatus("Instalando app no tablet…")
            guard let apk = Bundle.main.path(forResource: "ExtendMac", ofType: "apk") else { return false }
            let r = ADB.run("-s", d, "install", "-r", apk)
            log("instalação: \(r.out)")
            guard r.ok else { setStatus("Instalação bloqueada no tablet"); return false }
        }
        let rev = ADB.run("-s", d, "reverse", "tcp:\(port)", "tcp:\(port)")
        ADB.run("-s", d, "shell", "input", "keyevent", "KEYCODE_WAKEUP")
        let s = ADB.run("-s", d, "shell", "am", "start", "-n", "\(package)/.MainActivity", "--es", "token", token)
        log("tablet pronto: \(rev.out) / \(s.out)")
        setStatus("Abrindo no tablet…")
        return rev.ok && s.ok
    }

    // MARK: conexão

    private func listen() throws {
        let s = socket(AF_INET, SOCK_STREAM, 0)
        var one: Int32 = 1
        setsockopt(s, SOL_SOCKET, SO_REUSEADDR, &one, 4)
        _ = fcntl(s, F_SETFD, FD_CLOEXEC)
        var a = sockaddr_in()
        a.sin_family = sa_family_t(AF_INET)
        a.sin_port = port.bigEndian
        a.sin_addr.s_addr = inet_addr("127.0.0.1")
        let ok = withUnsafePointer(to: &a) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(s, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        guard ok == 0, Darwin.listen(s, 4) == 0 else { throw Failure("Porta \(port) ocupada") }
        Thread.detachNewThread {
            while true {
                let c = accept(s, nil, nil)
                if c < 0 { usleep(100_000); continue }
                _ = fcntl(c, F_SETFD, FD_CLOEXEC)
                var one: Int32 = 1
                setsockopt(c, IPPROTO_TCP, TCP_NODELAY, &one, 4)
                Thread.detachNewThread { self.serve(c) }
            }
        }
    }

    /// Lê o "olá" (token + resolução do painel) e depois as confirmações de quadro.
    private func serve(_ fd: Int32) {
        var tv = timeval(tv_sec: 3, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        guard let hello = readExactly(fd, 36), String(decoding: hello[0..<32], as: UTF8.self) == token else {
            close(fd); return
        }
        tv.tv_sec = 0
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        let w = Int(hello[32]) << 8 | Int(hello[33]), h = Int(hello[34]) << 8 | Int(hello[35])
        guard (640...4096).contains(w), (400...4096).contains(h) else { close(fd); return }
        log("cliente conectado, painel \(w)x\(h)")
        let s = Streamer(fd: fd, width: w & ~1, height: h & ~1)
        DispatchQueue.main.sync { self.attach(s, fd, w & ~1, h & ~1) }
        while let b = readExactly(fd, 4) {
            s.ack(UInt32(b[0]) << 24 | UInt32(b[1]) << 16 | UInt32(b[2]) << 8 | UInt32(b[3]))
        }
        log("cliente saiu")
        shutdown(fd, SHUT_RDWR)
        s.stop()
        DispatchQueue.main.sync { self.detach(s) }
        close(fd)
    }

    private func readExactly(_ fd: Int32, _ n: Int) -> [UInt8]? {
        var buf = [UInt8](repeating: 0, count: n), got = 0
        while got < n {
            let r = buf.withUnsafeMutableBytes { read(fd, $0.baseAddress! + got, n - got) }
            if r < 0 && errno == EINTR { continue }
            if r <= 0 { return nil }
            got += r
        }
        return buf
    }

    private func attach(_ s: Streamer, _ fd: Int32, _ w: Int, _ h: Int) {
        dropClient()
        generation += 1
        streamer = s; clientFD = fd
        if display == nil || displaySize != (w, h) {
            display = nil
            display = makeDisplay(w, h)
            displaySize = (w, h)
        }
        guard let id = display?.displayID, id != 0 else {
            setStatus("Não consegui criar o monitor virtual")
            log("CGVirtualDisplay falhou"); shutdown(fd, SHUT_RDWR); return
        }
        let fail: (String) -> Void = { m in
            log(m); self.setStatus(m); shutdown(fd, SHUT_RDWR)
        }
        s.onFailure = { m in DispatchQueue.main.async { if self.streamer === s { fail(m) } } }
        Task { @MainActor in
            do {
                try await s.start(displayID: id)
                guard self.streamer === s else { return }
                self.setStatus("Tablet conectado")
                let b = CGDisplayBounds(id)
                log("transmitindo display \(id), área \(Int(b.width))x\(Int(b.height)) em (\(Int(b.minX)),\(Int(b.minY)))")
            } catch { if self.streamer === s { fail("Falha: \(error.localizedDescription)") } }
        }
    }

    private func dropClient() {
        if clientFD >= 0 { shutdown(clientFD, SHUT_RDWR) }
        clientFD = -1; streamer = nil
    }

    private func detach(_ s: Streamer) {
        guard streamer === s || streamer == nil else { return }
        streamer = nil; clientFD = -1
        generation += 1
        let g = generation
        setStatus("Tablet desconectado")
        // Uma folga para reconexões rápidas não embaralharem as janelas.
        DispatchQueue.main.asyncAfter(deadline: .now() + 5) {
            if self.generation == g { self.display = nil; log("monitor virtual removido") }
        }
    }

    private func makeDisplay(_ w: Int, _ h: Int) -> CGVirtualDisplay? {
        let d = CGVirtualDisplayDescriptor()
        d.queue = .main
        d.name = "Tablet Android"
        d.vendorID = 0xE0AC; d.productID = 0x2732; d.serialNum = 1
        // Até 1,25x o painel, para oferecer um modo com mais espaço (reduzido na captura).
        d.maxPixelsWide = UInt32(w * 5 / 4); d.maxPixelsHigh = UInt32(h * 5 / 4)
        d.sizeInMillimeters = CGSize(width: 260, height: 260 * Double(h) / Double(w))
        d.redPrimary = CGPoint(x: 0.64, y: 0.33); d.greenPrimary = CGPoint(x: 0.30, y: 0.60)
        d.bluePrimary = CGPoint(x: 0.15, y: 0.06); d.whitePoint = CGPoint(x: 0.3127, y: 0.3290)
        guard let v = CGVirtualDisplay(descriptor: d) else { return nil }
        let s = CGVirtualDisplaySettings()
        s.hiDPI = 1
        // Em pontos (Retina 2x): nativo, 1,125x e 1,25x.
        s.modes = [8, 9, 10].map {
            CGVirtualDisplayMode(width: UInt32(w * $0 / 16), height: UInt32(h * $0 / 16), refreshRate: 60)
        }
        return v.apply(s) ? v : nil
    }
}

let app = NSApplication.shared
let delegate = App()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
