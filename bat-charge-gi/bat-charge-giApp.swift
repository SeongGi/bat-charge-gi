import SwiftUI
import Sparkle
import ServiceManagement

@main
struct bat_charge_giApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var appDelegate
    
    var body: some Scene {
        // 1. Settings 씬이 메인이 되면 시작 시 아무 창도 뜨지 않습니다.
        // Settings 씬을 메인으로 두어 부팅 시 빈 창이 뜨는 것 방지
        Settings {
            EmptyView()
        }
        
        // 대시보드 창은 메인 Scene 목록에서 제외하거나 필요할 때만 호출되도록 관리
        // WindowGroup 대신 개별 Window로 정의 (SwiftUI 4.0+)
        Window("고급 배터리 통계", id: "dashboard") {
            DashboardView()
        }
    }
}

class AppDelegate: NSObject, NSApplicationDelegate {
    var statusItem: NSStatusItem?
    var popover = NSPopover()
    var timer: Timer?
    var updaterController: SPUStandardUpdaterController!
    
    // App Nap 방지용 활동 토큰
    var activity: NSObjectProtocol?
    
    // 윈도우 실시간 감시용 옵저버
    var windowObserver: NSObjectProtocol?
    
    func applicationWillFinishLaunching(_ notification: Notification) {
        // ── 1. 중복 실행 원천 차단 (Early Exit) ──
        // 초기 부팅 시 여러 기작(LaunchAgent + LoginItem 등)으로 중복 실행되는 것을 방지합니다.
        // ⚠ race condition 방지: 재부팅 직후 launchd와 SMAppService가 거의 동시에
        //   앱을 띄울 수 있으므로, 0.5초 대기 후 재확인합니다.
        let bundleID = Bundle.main.bundleIdentifier ?? "com.seonggi.bat-charge-gi"
        let currentPID = ProcessInfo.processInfo.processIdentifier
        
        let runningApps = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
        let otherApps = runningApps.filter { $0.processIdentifier != currentPID && !$0.isTerminated }
        
        if !otherApps.isEmpty {
            // 0.5초 후 상대 프로세스가 아직 살아있는지 재확인 (exit 78로 죽는 인스턴스일 수 있음)
            Thread.sleep(forTimeInterval: 0.5)
            let stillRunning = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
                .filter { $0.processIdentifier != currentPID && !$0.isTerminated }
            if !stillRunning.isEmpty {
                let otherPIDs = stillRunning.map { String($0.processIdentifier) }.joined(separator: ", ")
                print("Singleton: Another instance is already running (PIDs: \(otherPIDs)). Exiting this instance (PID: \(currentPID)).")
                NSApplication.shared.terminate(nil)
                return
            }
        }
    }
    
    func applicationDidFinishLaunching(_ notification: Notification) {
        // ── 윈도우 실시간 감시: 초기 부팅 및 활성화 시 빈 설정 창(Settings 씬)이 나타나는 버그 해결 ──
        windowObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.didBecomeKeyNotification,
            object: nil,
            queue: .main
        ) { notification in
            guard let window = notification.object as? NSWindow else { return }
            let className = window.className
            let title = window.title
            
            // NSStatusBarWindow, NSPanel, NSPopover가 아닌 일반 윈도우 대상
            if className != "NSStatusBarWindow" && className != "NSPanel" && !className.contains("NSPopover") {
                // 타이틀에 "설정", "Settings", "Preferences"가 포함되거나 타이틀이 비어있는 빈 설정 창을 즉시 닫음
                if title.contains("설정") || title.contains("Settings") || title.contains("Preferences") || title.isEmpty {
                    print("Window Monitor: Automatically closing unexpected window: \(title) (\(className))")
                    window.setIsVisible(false)
                    window.close()
                }
            }
        }
        
        // 실행 시점에 이미 생성된 예기치 않은 창이 있다면 즉시 닫기 시도
        NSApplication.shared.windows.forEach { window in
            let className = window.className
            let title = window.title
            if className != "NSStatusBarWindow" && className != "NSPanel" && !className.contains("NSPopover") {
                if title.contains("설정") || title.contains("Settings") || title.contains("Preferences") || title.isEmpty {
                    window.setIsVisible(false)
                    window.close()
                }
            }
        }

        // ── 핵심 조치: 앱 번들 무결성 자동 복구 ──
        // Sparkle 업데이트 또는 Finder 복사 시 macOS가 com.apple.FinderInfo,
        // com.apple.quarantine, com.apple.provenance 등의 확장속성을 부착합니다.
        // 이런 속성이 남아있으면 "resource fork or similar detritus" 오류로
        // 코드서명이 무효화되어 다음 실행 시 Sparkle.framework 로드가 실패합니다.
        // 앱이 살아있는 지금 이 시점에 정리해두면 다음 실행 때 문제가 없습니다.
        DispatchQueue.global(qos: .background).async {
            let appPath = Bundle.main.bundleURL.path
            
            // 1. 모든 확장속성 재귀적 제거
            let xattrTask = Process()
            xattrTask.executableURL = URL(fileURLWithPath: "/usr/bin/xattr")
            xattrTask.arguments = ["-cr", appPath]
            try? xattrTask.run()
            xattrTask.waitUntilExit()
            
            // 2. 리소스포크 파일(._XXX) 정리
            let dotClean = Process()
            dotClean.executableURL = URL(fileURLWithPath: "/usr/sbin/dot_clean")
            dotClean.arguments = [appPath]
            try? dotClean.run()
            dotClean.waitUntilExit()
            
            // 3. 코드서명 검증 → 실패하면 자동 재서명
            let verifyTask = Process()
            verifyTask.executableURL = URL(fileURLWithPath: "/usr/bin/codesign")
            verifyTask.arguments = ["--verify", "--deep", "--strict", appPath]
            try? verifyTask.run()
            verifyTask.waitUntilExit()
            
            if verifyTask.terminationStatus != 0 {
                print("⚠️ Code signature invalid — attempting self-repair...")
                
                // Sparkle XPC 서비스 재서명
                let xpcBase = "\(appPath)/Contents/Frameworks/Sparkle.framework/Versions/B/XPCServices"
                for xpc in ["Downloader.xpc", "Installer.xpc"] {
                    let sign = Process()
                    sign.executableURL = URL(fileURLWithPath: "/usr/bin/codesign")
                    sign.arguments = ["--force", "--options", "runtime", "--sign", "-", "\(xpcBase)/\(xpc)"]
                    try? sign.run()
                    sign.waitUntilExit()
                }
                
                // Sparkle 내부 바이너리 재서명
                let sparkleBase = "\(appPath)/Contents/Frameworks/Sparkle.framework/Versions/B"
                for comp in ["Autoupdate", "Updater.app", "Sparkle"] {
                    let sign = Process()
                    sign.executableURL = URL(fileURLWithPath: "/usr/bin/codesign")
                    sign.arguments = ["--force", "--options", "runtime", "--sign", "-", "\(sparkleBase)/\(comp)"]
                    try? sign.run()
                    sign.waitUntilExit()
                }
                
                // Sparkle 프레임워크 전체
                let signFw = Process()
                signFw.executableURL = URL(fileURLWithPath: "/usr/bin/codesign")
                signFw.arguments = ["--force", "--options", "runtime", "--sign", "-",
                                    "\(appPath)/Contents/Frameworks/Sparkle.framework"]
                try? signFw.run()
                signFw.waitUntilExit()
                
                // 앱 번들 전체 재서명
                let signApp = Process()
                signApp.executableURL = URL(fileURLWithPath: "/usr/bin/codesign")
                signApp.arguments = ["--force", "--deep", "--options", "runtime", "--sign", "-", appPath]
                try? signApp.run()
                signApp.waitUntilExit()
                
                print("✅ Self-repair completed (exit: \(signApp.terminationStatus))")
            } else {
                print("✅ Code signature valid")
            }
        }
        
        // ── 재부팅 후 자동실행 실패 방지 핵심 조치: LaunchAgent plist 자동 마이그레이션 ──
        // 구버전 plist가 바이너리 직접 실행 경로를 사용하면 ad-hoc 서명 앱에서
        // exit code 78 (EX_CONFIG)로 실패합니다. 앱 시작 시마다 plist를 검증하고
        // 필요하면 'open -b <bundleID>' 방식으로 자동 교체합니다.
        migrateLaunchAgentIfNeeded()

        // App Nap 방지: 메뉴바 아이콘이 절전 모드에 빠져 멈추는 것 방지 (중요)
        activity = ProcessInfo.processInfo.beginActivity(
            options: [.userInitiated, .background, .latencyCritical],
            reason: "Keeping menu bar icon active"
        )
        
        // 1. 메뉴바 아이콘 즉시 생성
        setupStatusItem()
        
        // 2. 팝업 뷰 초기화 (기존 프로퍼티 방식 복구)
        var contentView = ContentView()
        contentView.onUpdateCheck = { [weak self] in
            self?.updaterController.checkForUpdates(nil)
        }
        popover.contentViewController = NSHostingController(rootView: contentView)
        popover.behavior = .transient
        
        // 3. 업데이트 컨트롤러 초기화
        updaterController = SPUStandardUpdaterController(startingUpdater: true, updaterDelegate: nil, userDriverDelegate: nil)
        
        // 4. 아이콘 주기적 업데이트 (10초)
        //    ── 핵심 조치 2: 상태 갱신마다 statusItem이 살아있는지 확인/복구 ──
        timer = Timer.scheduledTimer(withTimeInterval: 10.0, repeats: true) { [weak self] _ in
            guard let self = self else { return }
            // statusItem이 어떤 이유로 nil이 된 경우 자동 복구
            if self.statusItem == nil || self.statusItem?.button == nil {
                print("⚠️ StatusItem lost, recreating...")
                self.setupStatusItem()
            }
            self.updateBatteryIcon()
        }
        updateBatteryIcon()
        
        // 5. 데몬 상태 확인
        DaemonManager.shared.checkDaemonStatus()
        
        // 6. 시작 시 불필요하게 뜬 모든 창 닫기 (메뉴바 앱 전용 강력 조치)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
            NSApplication.shared.windows.forEach { window in
                let className = window.className
                if className != "NSStatusBarWindow" && className != "NSPanel" && !className.contains("NSPopover") {
                    print("Startup Cleanup: Closing unexpected window: \(window.title) (\(className))")
                    window.setIsVisible(false)
                    window.close()
                }
            }
        }
    }

    /// 메뉴바 아이콘(statusItem)을 생성하거나 복구합니다.
    /// 재부팅 후 아이콘이 소멸하는 경우를 대비해 별도 메서드로 분리하였습니다.
    func setupStatusItem() {
        // 이미 정상 상태면 재생성하지 않음
        if let item = statusItem, item.button != nil {
            item.isVisible = true
            return
        }

        // 새로 생성
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)

        guard let button = statusItem?.button else {
            print("❌ Failed to create statusItem button")
            return
        }

        button.isEnabled = true
        // isVisible 명시적으로 true (macOS가 숨겨버릴 수 있음)
        statusItem?.isVisible = true

        let img = NSImage(systemSymbolName: "battery.100.bolt", accessibilityDescription: "Battery Manager")
        img?.isTemplate = true
        button.image = img
        button.title = "--"
        button.target = self
        button.action = #selector(togglePopover(_:))
        print("✅ StatusItem setup complete")
    }
    
    // MARK: - LaunchAgent plist 자동 마이그레이션
    /// 디스크의 LaunchAgent plist가 구버전(바이너리 직접 실행)이면
    /// 'open -b <bundleID>' 방식으로 자동 교체합니다.
    /// 이렇게 하면 재부팅 시 코드서명 검증(exit 78) 실패가 발생하지 않습니다.
    private func migrateLaunchAgentIfNeeded() {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let plistPath = "\(home)/Library/LaunchAgents/com.seonggi.bat-charge-gi.plist"
        
        guard FileManager.default.fileExists(atPath: plistPath) else {
            // plist 자체가 없으면 자동실행 설정이 꺼져있는 것이므로 skip
            // 단, UserDefaults에 사용자 의도가 있으면 새로 만들어줌
            if UserDefaults.standard.bool(forKey: "UserIntent_LaunchAtLogin") {
                print("🔄 LaunchAgent plist missing but user wants auto-launch. Creating...")
                writeFreshLaunchAgentPlist(to: plistPath)
            }
            return
        }
        
        // 기존 plist 내용을 읽어서 구버전인지 확인
        guard let data = FileManager.default.contents(atPath: plistPath),
              let content = String(data: data, encoding: .utf8) else {
            return
        }
        
        // 구버전 판별: 'open' 명령 대신 바이너리 직접 경로가 쓰여있는 경우
        let isOldFormat = !content.contains("/usr/bin/open") && (
            content.contains("Contents/MacOS/bat-charge-gi") ||
            content.contains("bat-charge-gi.app/Contents/MacOS")
        )
        
        if isOldFormat {
            print("⚠️ 구버전 LaunchAgent plist 감지 → 자동 마이그레이션 시작")
            writeFreshLaunchAgentPlist(to: plistPath)
        } else {
            print("✅ LaunchAgent plist가 최신 형식입니다.")
        }
    }
    
    /// 최신 형식의 LaunchAgent plist를 디스크에 쓰고 launchd에 재등록합니다.
    private func writeFreshLaunchAgentPlist(to plistPath: String) {
        let plistContent = """
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        <plist version="1.0">
        <dict>
            <key>Label</key>
            <string>com.seonggi.bat-charge-gi</string>
            <key>ProgramArguments</key>
            <array>
                <string>/usr/bin/open</string>
                <string>-b</string>
                <string>com.seonggi.bat-charge-gi</string>
            </array>
            <key>RunAtLoad</key>
            <true/>
            <key>KeepAlive</key>
            <false/>
            <key>ThrottleInterval</key>
            <integer>10</integer>
            <key>LimitLoadToSessionType</key>
            <string>Aqua</string>
            <key>StandardErrorPath</key>
            <string>/tmp/com.seonggi.bat-charge-gi.err.log</string>
            <key>StandardOutPath</key>
            <string>/tmp/com.seonggi.bat-charge-gi.out.log</string>
        </dict>
        </plist>
        """
        
        // 기존 서비스를 먼저 해제 (오류 무시)
        let bootout = Process()
        bootout.executableURL = URL(fileURLWithPath: "/bin/launchctl")
        bootout.arguments = ["bootout", "gui/\(getuid())", plistPath]
        try? bootout.run()
        bootout.waitUntilExit()
        
        // 새 plist 쓰기
        let dir = (plistPath as NSString).deletingLastPathComponent
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        try? plistContent.write(toFile: plistPath, atomically: true, encoding: .utf8)
        
        // launchd에 재등록
        let bootstrap = Process()
        bootstrap.executableURL = URL(fileURLWithPath: "/bin/launchctl")
        bootstrap.arguments = ["bootstrap", "gui/\(getuid())", plistPath]
        try? bootstrap.run()
        bootstrap.waitUntilExit()
        
        print("✅ LaunchAgent plist를 최신 형식으로 마이그레이션 완료 (open -b 방식)")
    }

    @objc func updateBatteryIcon() {
        DispatchQueue.global(qos: .userInitiated).async {
            let task = Process()
            task.executableURL = URL(fileURLWithPath: "/usr/bin/pmset")
            task.arguments = ["-g", "batt"]
            let pipe = Pipe()
            task.standardOutput = pipe
            
            do {
                try task.run()
                task.waitUntilExit()
                let data = pipe.fileHandleForReading.readDataToEndOfFile()
                if let output = String(data: data, encoding: .utf8)?.lowercased() {
                    var percentage = 100
                    if let regex = try? NSRegularExpression(pattern: "(\\d+)%"),
                       let match = regex.firstMatch(in: output, range: NSRange(output.startIndex..., in: output)),
                       let range = Range(match.range(at: 1), in: output),
                       let val = Int(output[range]) {
                        percentage = val
                    }
                    
                    let isCharging = output.contains("charging") && !output.contains("not charging") && !output.contains("discharging")
                    let isOnAC = output.contains("ac power")
                    
                    let level: String
                    if percentage <= 12 { level = "0" }
                    else if percentage <= 37 { level = "25" }
                    else if percentage <= 62 { level = "50" }
                    else if percentage <= 87 { level = "75" }
                    else { level = "100" }
                    
                    DispatchQueue.main.async {
                        guard let button = self.statusItem?.button else { return }
                        
                        // 항상 아이콘이 흐려지지 않도록 명시적으로 활성화
                        button.isEnabled = true
                        
                        let iconName: String
                        if isCharging { iconName = "bolt.fill" }
                        else if isOnAC { iconName = "powerplug.fill" }
                        else { iconName = "battery.\(level)" }
                        
                        let config = NSImage.SymbolConfiguration(pointSize: 13, weight: .medium)
                        let icon = NSImage(systemSymbolName: iconName, accessibilityDescription: nil)?
                            .withSymbolConfiguration(config)
                        icon?.isTemplate = true
                        
                        button.image = icon
                        button.title = "\(percentage)%"
                    }
                }
            } catch {
                print("Update failed: \(error)")
            }
        }
    }
    
    @objc func togglePopover(_ sender: AnyObject?) {
        if let button = statusItem?.button {
            if popover.isShown {
                popover.performClose(sender)
            } else {
                popover.show(relativeTo: button.bounds, of: button, preferredEdge: NSRectEdge.minY)
                NSApp.activate(ignoringOtherApps: true)
            }
        }
    }
    
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        return false
    }
}
