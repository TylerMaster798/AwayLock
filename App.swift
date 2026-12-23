import AppKit
import AVFoundation
import Vision
import ServiceManagement

func now() -> Double { CMClockGetTime(CMClockGetHostTimeClock()).seconds }
func unlocked() -> Bool {
    guard let d = CGSessionCopyCurrentDictionary() as? [String:Any],
          d["kCGSSessionOnConsoleKey"] as? Bool == true else { return false }
    return d["CGSSessionScreenIsLocked"] as? Bool != true
}
func lockScreen() -> Bool {
    guard let h = dlopen("/System/Library/PrivateFrameworks/login.framework/login", RTLD_LAZY),
          let s = dlsym(h,"SACLockScreenImmediate") else { return false }
    unsafeBitCast(s,to:(@convention(c) () -> Void).self)()
    return true
}

final class Camera: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate {
    let session = AVCaptureSession()
    let queue = DispatchQueue(label:"camera")
    let mutex = NSLock()
    var frame: CMSampleBuffer?
    var revision = 0
    var device: AVCaptureDevice?
    var previous = 0.0
    func invalidate() {
        mutex.lock(); frame = nil; revision += 1; mutex.unlock()
    }
    func take() -> (CMSampleBuffer?,Int) {
        mutex.lock(); defer { frame = nil; mutex.unlock() }
        return (frame,revision)
    }
    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        mutex.lock()
        let stamp = CMSampleBufferGetPresentationTimeStamp(sampleBuffer).seconds
        if stamp <= previous || stamp - previous > 0.35 { revision += 1 }
        previous = stamp; frame = sampleBuffer; mutex.unlock()
    }
    func captureOutput(_ output: AVCaptureOutput, didDrop sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) { invalidate() }
    func start(_ ready: @escaping (Bool)->Void) {
        queue.async { [self] in
            guard let d = AVCaptureDevice.default(for:.video),
                  let input = try? AVCaptureDeviceInput(device:d), session.canAddInput(input) else {
                DispatchQueue.main.async { ready(false) }; return
            }
            device = d
            session.addInput(input)
            if session.canSetSessionPreset(.vga640x480) { session.sessionPreset = .vga640x480 }
            let out = AVCaptureVideoDataOutput()
            out.alwaysDiscardsLateVideoFrames = true
            out.setSampleBufferDelegate(self,queue:queue)
            guard session.canAddOutput(out) else { DispatchQueue.main.async { ready(false) }; return }
            session.addOutput(out)
            guard let format = [kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, kCVPixelFormatType_420YpCbCr8BiPlanarFullRange].first(where: { out.availableVideoPixelFormatTypes.contains($0) }) else {
                DispatchQueue.main.async { ready(false) }; return
            }
            out.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: format]
            NotificationCenter.default.addObserver(self, selector:#selector(runtimeError), name:AVCaptureSession.runtimeErrorNotification, object:session)
            session.startRunning()
            DispatchQueue.main.async { ready(true) }
        }
    }
    @objc func runtimeError(_ note:Notification) { invalidate() }
    func stop() { queue.async { self.session.stopRunning(); self.invalidate() } }
    var valid: Bool {
        session.isRunning && device?.isConnected == true &&
        !session.inputs.isEmpty && AVCaptureDevice.authorizationStatus(for:.video) == .authorized
    }
    static func detect(_ b: CMSampleBuffer) -> Observation {
        guard CMSampleBufferDataIsReady(b), let px = CMSampleBufferGetImageBuffer(b),
              CVPixelBufferIsPlanar(px), CVPixelBufferLockBaseAddress(px,.readOnly) == kCVReturnSuccess else { return .unknown }
        let visible: Bool = {
            defer { CVPixelBufferUnlockBaseAddress(px,.readOnly) }
            guard let ptr = CVPixelBufferGetBaseAddressOfPlane(px,0)?.assumingMemoryBound(to:UInt8.self) else { return false }
            var lo = 255, hi = 0
            for y in stride(from:0,to:CVPixelBufferGetHeightOfPlane(px,0),by:12) {
                for x in stride(from:0,to:CVPixelBufferGetWidthOfPlane(px,0),by:12) {
                    let v = Int(ptr[y*CVPixelBufferGetBytesPerRowOfPlane(px,0)+x])
                    lo = min(lo,v); hi = max(hi,v)
                }
            }
            return hi > 45 && hi-lo > 22 && lo < 220
        }()
        guard visible else { return .unknown }
        let body = VNDetectHumanRectanglesRequest()
        body.upperBodyOnly = true
        let face = VNDetectFaceRectanglesRequest()
        do {
            try VNImageRequestHandler(cvPixelBuffer:px,options:[:]).perform([body,face])
            guard let people = body.results, let faces = face.results else { return .unknown }
            return people.isEmpty && faces.isEmpty ? .absent : .present
        } catch { return .unknown }
    }
}

final class App: NSObject, NSApplicationDelegate {
    let item = NSStatusBar.system.statusItem(withLength:NSStatusItem.variableLength)
    let menu = NSMenu()
    let status = NSMenuItem()
    var toggleItem = NSMenuItem(), login = NSMenuItem()
    var choices = [NSMenuItem]()
    var camera: Camera?
    var state = Presence()
    var rest = CameraRest()
    var inputTimer: Timer?
    var blocks = Set<String>()
    var paused = UserDefaults.standard.bool(forKey:"paused")
    var timer: Timer?
    var revision = 0
    var epoch = 0
    let vision = DispatchQueue(label:"vision",qos:.utility)
    func show(_ s:String, resting: Bool = false) {
        status.title = s
        item.button?.toolTip = "离席锁屏 · " + s
        item.button?.image = NSImage(systemSymbolName: paused ? "pause.circle" : resting ? "video.slash" : camera == nil ? "lock.trianglebadge.exclamationmark" : "person.badge.clock",accessibilityDescription:"离席锁屏") ?? NSImage(systemSymbolName:"lock",accessibilityDescription:"离席锁屏")
        toggleItem.title = paused ? "恢复检测" : "暂停检测"
    }
    func add(_ title:String,_ action:Selector) -> NSMenuItem {
        let i = menu.addItem(withTitle:title,action:action,keyEquivalent:"")
        i.target = self; return i
    }
    func applicationDidFinishLaunching(_ notification: Notification) {
        if NSRunningApplication.runningApplications(withBundleIdentifier:Bundle.main.bundleIdentifier!).count > 1 { NSApp.terminate(nil); return }
        item.menu = menu
        menu.addItem(status)
        menu.addItem(withTitle:"连续无人超过 5 秒锁屏",action:nil,keyEquivalent:"")
        toggleItem = add("",#selector(toggle))
        UserDefaults.standard.register(defaults:["cameraRest":true])
        rest.enabled = UserDefaults.standard.bool(forKey:"cameraRest")
        let energy = add("省电模式 · 空闲 30 秒后开启摄像头", #selector(toggleRest(_:)))
        energy.state = rest.enabled ? .on : .off
        _ = add("重新连接摄像头",#selector(refresh))
        _ = add("打开相机权限设置…",#selector(settings))
        menu.addItem(.separator())
        let saved = UserDefaults.standard.double(forKey:"interval")
        for n in [0.5,1,2,5] as [Double] {
            if saved == n { state.interval = n }
            let i = add("检测间隔  \(n.formatted()) 秒",#selector(change(_:)))
            i.representedObject = n; choices.append(i)
        }
        mark()
        menu.addItem(.separator())
        login = add("登录时启动",#selector(loginToggle))
        loginMark()
        _ = add("退出离席锁屏",#selector(quit))
        let w = NSWorkspace.shared.notificationCenter
        for (a,b,k) in [(NSWorkspace.willSleepNotification,NSWorkspace.didWakeNotification,"sleep"),
                        (NSWorkspace.screensDidSleepNotification,NSWorkspace.screensDidWakeNotification,"display"),
                        (NSWorkspace.sessionDidResignActiveNotification,NSWorkspace.sessionDidBecomeActiveNotification,"session")] {
            watch(w,a,b,k)
        }
        watch(DistributedNotificationCenter.default(),Notification.Name("com.apple.screenIsLocked"),Notification.Name("com.apple.screenIsUnlocked"),"locked")
        refresh()
    }
    func watch(_ c:NotificationCenter,_ a:Notification.Name,_ b:Notification.Name,_ k:String) {
        _ = c.addObserver(forName:a,object:nil,queue:.main) { _ in self.blocks.insert(k); self.refresh() }
        _ = c.addObserver(forName:b,object:nil,queue:.main) { _ in
            self.blocks.remove(k)
            if k == "locked" {
                self.rest.returned(at:now())
                self.state.rearm()
            }
            self.refresh()
        }
    }
    @objc func quit() { NSApp.terminate(nil) }
    @objc func settings() { NSWorkspace.shared.open(URL(string:"x-apple.systempreferences:com.apple.preference.security?Privacy_Camera")!) }
    @objc func toggle() { paused.toggle(); UserDefaults.standard.set(paused,forKey:"paused"); refresh() }
    func mark() { for i in choices { i.state = i.representedObject as? Double == state.interval ? .on : .off } }
    @objc func change(_ i:NSMenuItem) {
        state.interval = i.representedObject as! Double
        UserDefaults.standard.set(state.interval,forKey:"interval"); mark(); refresh()
    }
    func loginMark() {
        let s = SMAppService.mainApp.status
        login.state = s == .enabled ? .on : .off
        login.title = s == .requiresApproval ? "登录启动待批准 · 打开设置…" : "登录时启动"
    }
    @objc func loginToggle() {
        let service = SMAppService.mainApp
        do {
            switch service.status {
            case .enabled: try service.unregister()
            case .requiresApproval: SMAppService.openSystemSettingsLoginItems()
            default: try service.register()
            }
        } catch { show("登录项设置失败"); NSLog("%@",error.localizedDescription) }
        loginMark()
    }
    @objc func toggleRest(_ sender: NSMenuItem) {
        rest.enabled.toggle()
        UserDefaults.standard.set(rest.enabled, forKey:"cameraRest")
        sender.state = rest.enabled ? .on : .off
        refresh()
    }

    func restRemaining() -> Double {
        guard rest.enabled else { return 0 }
        let idle = CGEventSource.secondsSinceLastEventType(.hidSystemState,
            eventType:CGEventType(rawValue:UInt32.max)!)
        return rest.remaining(at:now(), idle:idle)
    }

    func stopForInput() -> Bool {
        guard restRemaining() > 0 else { return false }
        refresh()
        return true
    }

    @objc func refresh() {
        inputTimer?.invalidate()
        inputTimer = nil
        epoch += 1; timer?.invalidate(); state.reset(); camera?.stop(); camera = nil
        guard !paused else { show("已暂停"); return }
        guard blocks.isEmpty && unlocked() else { show("等待屏幕或会话恢复"); later(2) { self.refresh() }; return }
        switch AVCaptureDevice.authorizationStatus(for:.video) {
        case .authorized: break
        case .notDetermined:
            show("等待相机授权")
            AVCaptureDevice.requestAccess(for:.video) { _ in DispatchQueue.main.async { self.refresh() } }; return
        default: show("未获相机权限 · 请授权后重新连接"); return
        }
        let wait = restRemaining()
        if wait > 0 {
            show("省电中 · 摄像头已关闭，空闲 30 秒后检测", resting:true)
            later(wait) { self.refresh() }
            return
        }
        if rest.enabled {
            let monitor = Timer(timeInterval:0.5, repeats:true) { [weak self] _ in
                _ = self?.stopForInput()
            }
            inputTimer = monitor
            RunLoop.main.add(monitor, forMode:.common)
        }
        let c = Camera(); camera = c; revision = 0
        show("正在连接摄像头…")
        c.start { ok in
            guard self.camera === c else { return }
            guard ok else { self.inputTimer?.invalidate(); self.camera = nil; self.show("摄像头不可用 · 请重新连接"); return }
            self.schedule(0.4)
        }
    }
    func later(_ t:Double,_ f:@escaping ()->Void) {
        timer?.invalidate()
        let timer = Timer(timeInterval:t,repeats:false) { _ in f() }
        self.timer = timer; RunLoop.main.add(timer,forMode:.common)
    }
    func schedule(_ t:Double) { later(t) { self.tick() } }
    func unknown() { state.reset(); show("无有效画面 · 暂停计时"); schedule(0.5) }
    func tick() {
        guard let c = camera, !stopForInput() else { return }
        guard unlocked(), c.valid else { refreshWithDelay(); return }
        let (frame,r) = c.take()
        if revision != r { state.reset(); revision = r }
        guard let frame else { unknown(); return }
        let time = CMSampleBufferGetPresentationTimeStamp(frame).seconds
        guard (0...0.3).contains(now()-time) else { unknown(); return }
        let generation = epoch
        vision.async {
            let result = Camera.detect(frame)
            DispatchQueue.main.async { [self] in
                guard epoch == generation, !stopForInput() else { return }
                guard c.valid, unlocked() else { refreshWithDelay(); return }
                c.mutex.lock(); let intact = c.revision == r; c.mutex.unlock()
                guard intact, now()-time < 0.5, result != .unknown else { unknown(); return }
                if state.observe(result,at:time) {
                    show(lockScreen() ? "已请求锁屏 · 等待有人" : "锁屏接口不可用")
                } else if state.latched { show("等待有人后重新布防") }
                else if let start = state.start { show(String(format:"复核中 · 无人 %.1f 秒",time-start)) }
                else { show("检测中 · 有人") }
                schedule(state.delay)
            }
        }
    }
    func refreshWithDelay() {
        inputTimer?.invalidate()
        state.reset(); camera?.stop(); camera = nil; show("检测中断 · 等待恢复")
        later(2) { self.refresh() }
    }
}
@main struct Main {
    static func main() {
        let app = NSApplication.shared
        let delegate = App()
        app.delegate = delegate
        withExtendedLifetime(delegate) { app.run() }
    }
}
