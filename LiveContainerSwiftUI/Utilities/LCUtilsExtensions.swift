//
//  LCUtilsExtensions.swift
//  LiveContainer
//
//  Created by s s on 2026/3/20.
//

import LocalAuthentication

extension LCUtils {
    public static let appGroupUserDefault = UserDefaults.init(suiteName: LCSharedUtils.appGroupID()) ?? UserDefaults.standard
    
    /// 解包 .deb 插件到目标文件夹，返回提取到的顶层文件名。失败抛可读中文错误。
    @discardableResult
    public static func extractDebTweak(at debUrl: URL, to folderUrl: URL) throws -> [String] {
        let names = NSMutableArray()
        var errorMessage: NSString?
        let ok = extractDebTweaks(debUrl.path, folderUrl.path, names, &errorMessage)
        if !ok {
            throw (errorMessage as String?) ?? "插件包解包失败"
        }
        return names.compactMap { $0 as? String }
    }

    @discardableResult
    public static func signTweaks(tweakFolderUrl: URL, force : Bool = false, progressHandler : ((Progress) -> Void)? = nil) async throws -> Int {
        let fm = FileManager.default
        // 文件夹里直接放的 .deb 先解包提取再签名（解包不需要证书，故在证书判断之前）；
        // 解包成功后删掉 .deb 本体，避免每次签名重复解包；失败改名 .deb.failed 不再重试、不挡启动
        extractDebFiles(in: tweakFolderUrl)
        guard LCSharedUtils.certificatePassword() != nil else {
            return 0
        }
        // a disabled folder is renamed to .disabled; skip it, it gets signed again once re-enabled
        if !fm.fileExists(atPath: tweakFolderUrl.path) {
            let disabledUrl = tweakFolderUrl.deletingLastPathComponent().appendingPathComponent(tweakFolderUrl.lastPathComponent + ".disabled")
            if fm.fileExists(atPath: disabledUrl.path) {
                return 0
            }
        }
        var isFolder :ObjCBool = false
        if(fm.fileExists(atPath: tweakFolderUrl.path, isDirectory: &isFolder) && !isFolder.boolValue) {
            return 0
        }
        
        // check if re-sign is needed
        // if signature is invalid, we need to re-sign. dylib and framework's main binary are supported
        // 递归扫描子文件夹（如专属插件文件夹），根目录点签名也能覆盖既有插件；
        // .framework 作为整体处理，不深入其内部。
        var fileURLs: [URL] = []
        func collectTweakFiles(in folder: URL) {
            guard let items = try? fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil) else {
                return
            }
            for item in items {
                var itemIsFolder: ObjCBool = false
                guard fm.fileExists(atPath: item.path, isDirectory: &itemIsFolder) else {
                    continue
                }
                let itemName = item.lastPathComponent
                let itemBase = itemName.hasSuffix(".disabled") ? String(itemName.dropLast(".disabled".count)) : itemName
                if itemIsFolder.boolValue && !itemBase.hasSuffix(".framework") {
                    collectTweakFiles(in: item)
                } else {
                    fileURLs.append(item)
                }
            }
        }
        collectTweakFiles(in: tweakFolderUrl)

        var filesToSign: [URL] = []
        
        for fileURL in fileURLs {
            var fileURL = fileURL
            let attributes = try fm.attributesOfItem(atPath: fileURL.path)
            let fileType = attributes[.type] as? FileAttributeType
            if(fileType != FileAttributeType.typeDirectory && fileType != FileAttributeType.typeRegular) {
                continue
            }
            let name = fileURL.lastPathComponent
            let baseName = name.hasSuffix(".disabled") ? String(name.dropLast(".disabled".count)) : name
            if(fileType == FileAttributeType.typeDirectory) {
                if(!baseName.hasSuffix(".framework")) {
                    continue
                }
                guard let frameworkBundle = Bundle(url: fileURL), let executableURL = frameworkBundle.executableURL else {
                    continue
                }
                fileURL = executableURL
            } else if (fileType == FileAttributeType.typeRegular && !baseName.hasSuffix(".dylib")) {
                continue
            }

            // 签名判断前先改写越狱 Hook 引擎依赖；改写会使原签名失效，改写过的文件必须强制重签
            let rewritten = rewriteJailbreakHookEngineDependencies(in: fileURL)
            if !force, !rewritten, checkCodeSignature((fileURL.path as NSString).utf8String) {
                continue;
            }
            
            filesToSign.append(fileURL)
        }
        
        if filesToSign.isEmpty {
            return 0
        }
        
        for fileURL in filesToSign {
            LCPatchAppBundleFixupARM64eSlice(fileURL)
        }
        
        try await withUnsafeThrowingContinuation({ c in
            let progress = signFiles(with: filesToSign) { success, error in
                if(success) {
                    c.resume()
                    return
                }
                
                guard let error else {
                    c.resume()
                    return
                }
                c.resume(throwing: error)
            }
            if let progress {
                progressHandler?(progress)
            }
        })
        return filesToSign.count
    }

    /// 递归找出文件夹里的 .deb 并解包到其所在文件夹（全局/专属由所在位置决定）。
    private static func extractDebFiles(in folderUrl: URL) {
        let fm = FileManager.default
        guard let items = try? fm.contentsOfDirectory(at: folderUrl, includingPropertiesForKeys: nil) else {
            return
        }
        for item in items {
            var isFolder: ObjCBool = false
            guard fm.fileExists(atPath: item.path, isDirectory: &isFolder) else {
                continue
            }
            let name = item.lastPathComponent
            if isFolder.boolValue {
                if !name.hasSuffix(".framework") && !name.hasSuffix(".disabled") {
                    extractDebFiles(in: item)
                }
            } else if name.lowercased().hasSuffix(".deb") {
                do {
                    let extracted = try extractDebTweak(at: item, to: folderUrl)
                    NSLog("%@", "[LC] .deb 解包完成: \(name) -> \(extracted.joined(separator: ", "))")
                    try? fm.removeItem(at: item)
                } catch {
                    NSLog("%@", "[LC] .deb 解包失败: \(name) \(error)")
                    try? fm.moveItem(at: item, to: folderUrl.appendingPathComponent(name + ".failed"))
                }
            }
        }
    }

    // MARK: - 越狱 Hook 引擎依赖改写

    /// 改写目标：LC 自带 CydiaSubstrate.framework 的 install name（46 字符），
    /// 主程序与 LiveProcess 的 rpath 均含指向包内 Frameworks 的条目，可正常解析。
    private static var hookEngineInstallName: String {
        "@rpath/CydiaSubstrate.framework/CydiaSubstrate"
    }

    /// 短槽位回退名（25 字符）：rootless 形态如 /var/jb/usr/lib/libsubstrate.dylib
    /// 槽位只有 40，长名塞不下。包内 Frameworks/libsubstrate.dylib 是指向
    /// CydiaSubstrate.framework/CydiaSubstrate 的符号链接（CI 打包时创建），
    /// dyld 按同一文件复用已预载的 substrate，不产生双实例。
    private static var hookEngineShortName: String {
        "@rpath/libsubstrate.dylib"
    }

    /// 判断依赖路径是否为越狱形态的 Hook 引擎（Substrate/Substitute/libhooker/ElleKit 等）。
    /// 按路径组件判断，不按文件名字串，避免误伤 Cephei、PreferenceLoader 等普通依赖。
    private static func isJailbreakHookEnginePath(_ path: String) -> Bool {
        if path == hookEngineInstallName || path == hookEngineShortName {
            return false
        }
        let lower = path.lowercased()
        let components = lower.split(separator: "/").map(String.init)
        guard let last = components.last else {
            return false
        }
        // 引擎名：框架形态，或 dylib 主干名（允许 libsubstrate.0.dylib 这类版本号后缀）
        var isEngine = components.contains {
            $0 == "cydiasubstrate.framework" || $0 == "substitute.framework" || $0 == "ellekit.framework"
        }
        if !isEngine, last.hasSuffix(".dylib") {
            var stem = String(last.dropLast(".dylib".count))
            if let dot = stem.lastIndex(of: "."),
               stem[stem.index(after: dot)...].allSatisfy({ $0.isNumber }) {
                stem = String(stem[..<dot])
            }
            isEngine = ["libsubstrate", "substrate", "libsubstitute", "substitute",
                        "libhooker", "libellekit", "ellekit", "cydiasubstrate"].contains(stem)
        }
        guard isEngine else {
            return false
        }
        // 越狱形态：绝对越狱路径
        if lower.hasPrefix("/library/") || lower.hasPrefix("/var/jb/")
            || lower.hasPrefix("/private/var/jb/") || lower.hasPrefix("/usr/lib/")
            || lower.hasPrefix("/private/preboot/") {
            return true
        }
        // @rpath 直挂的引擎 dylib，如 @rpath/libsubstrate.dylib；
        // @rpath/其他引擎.framework/某（如 Substitute）同样改写，
        // 只有已是改写目标的两种形态在函数开头被排除。
        if lower.hasPrefix("@rpath/") {
            return true
        }
        // @executable_path/@loader_path 下的 Frameworks 引擎形态：
        // 签名工具改过的插件常见 @executable_path/Frameworks/CydiaSubstrate.framework/CydiaSubstrate，
        // 但客体里 @executable_path 解析为客体包而非 LC 包，找不到自带引擎，必须改写。
        if lower.hasPrefix("@executable_path/") || lower.hasPrefix("@loader_path/") {
            return true
        }
        // @loader_path 等相对路径爬回越狱目录的形态
        return lower.contains("/usr/lib/") || lower.contains("/library/frameworks/")
            || lower.contains("/var/jb/") || lower.contains("frameworks/")
    }

    /// 扫描 Mach-O（fat 多切片、32/64 位、大小端）的依赖 load command，
    /// 把越狱 Hook 引擎依赖原地改写为 LC 自带 CydiaSubstrate 的 install name。
    /// 只改依赖，不改 LC_ID_DYLIB；新串塞不进原字符串槽位时跳过并记录，绝不溢出。
    /// 返回是否实际改写过（改写后签名失效，调用方必须强制重签）。
    private static func rewriteJailbreakHookEngineDependencies(in fileURL: URL) -> Bool {
        let data: Data
        do {
            data = try Data(contentsOf: fileURL)
        } catch {
            NSLog("%@", "[LC] 读取插件文件失败，跳过 Hook 引擎依赖改写: \(fileURL.path) \(error)")
            return false
        }
        let bytes = [UInt8](data)
        guard bytes.count >= 4 else {
            return false
        }

        func readU32(at offset: Int, littleEndian: Bool) -> UInt32? {
            guard offset >= 0, offset + 4 <= bytes.count else {
                return nil
            }
            let b0 = UInt32(bytes[offset])
            let b1 = UInt32(bytes[offset + 1])
            let b2 = UInt32(bytes[offset + 2])
            let b3 = UInt32(bytes[offset + 3])
            return littleEndian
                ? (b0 | b1 << 8 | b2 << 16 | b3 << 24)
                : (b0 << 24 | b1 << 16 | b2 << 8 | b3)
        }
        func readU64(at offset: Int, littleEndian: Bool) -> UInt64? {
            guard let low = readU32(at: offset, littleEndian: littleEndian),
                  let high = readU32(at: offset + 4, littleEndian: littleEndian) else {
                return nil
            }
            return littleEndian
                ? (UInt64(high) << 32 | UInt64(low))
                : (UInt64(low) << 32 | UInt64(high))
        }

        // 收集切片：fat/fat64 逐个切片，thin 则整文件一个切片
        var slices: [(offset: Int, size: Int)] = []
        let magic = Array(bytes[0..<4])
        let fatMagics: [[UInt8]] = [
            [0xCA, 0xFE, 0xBA, 0xBE], [0xBE, 0xBA, 0xFE, 0xCA], // fat
            [0xCA, 0xFE, 0xBA, 0xBF], [0xBF, 0xBA, 0xFE, 0xCA], // fat64
        ]
        if fatMagics.contains(magic) {
            let littleEndian = magic[0] == 0xBE || magic[0] == 0xBF
            let isFat64 = magic[0] == 0xBF || magic[3] == 0xBF
            let entrySize = isFat64 ? 32 : 20
            guard let archCount = readU32(at: 4, littleEndian: littleEndian),
                  archCount >= 1, archCount <= 64,
                  8 + Int(archCount) * entrySize <= bytes.count else {
                return false
            }
            for index in 0..<Int(archCount) {
                let entryOffset = 8 + index * entrySize
                let sliceOffset: UInt64?
                let sliceSize: UInt64?
                if isFat64 {
                    sliceOffset = readU64(at: entryOffset + 8, littleEndian: littleEndian)
                    sliceSize = readU64(at: entryOffset + 16, littleEndian: littleEndian)
                } else {
                    sliceOffset = readU32(at: entryOffset + 8, littleEndian: littleEndian).map(UInt64.init)
                    sliceSize = readU32(at: entryOffset + 12, littleEndian: littleEndian).map(UInt64.init)
                }
                guard let sliceOffset, let sliceSize,
                      sliceSize > 0,
                      sliceOffset < UInt64(bytes.count),
                      sliceOffset + sliceSize <= UInt64(bytes.count) else {
                    continue
                }
                slices.append((offset: Int(sliceOffset), size: Int(sliceSize)))
            }
        } else {
            slices.append((offset: 0, size: bytes.count))
        }

        // 依赖类 load command（不含 LC_ID_DYLIB 0xD，自身 id 不改）
        let dependencyCommands: Set<UInt32> = [
            0xC,        // LC_LOAD_DYLIB
            0x80000018, // LC_LOAD_WEAK_DYLIB
            0x1F,       // LC_REEXPORT_DYLIB
            0x80000023, // LC_LOAD_UPWARD_DYLIB
            0x20,       // LC_LAZY_LOAD_DYLIB
        ]
        let longNameBytes = Array(hookEngineInstallName.utf8)
        let shortNameBytes = Array(hookEngineShortName.utf8)
        var rewrites: [(offset: Int, capacity: Int, oldPath: String, newName: [UInt8])] = []

        for slice in slices {
            guard slice.offset + 4 <= bytes.count else {
                continue
            }
            let sliceMagic = Array(bytes[slice.offset..<(slice.offset + 4)])
            let is64: Bool
            let littleEndian: Bool
            switch sliceMagic {
            case [0xCE, 0xFA, 0xED, 0xFE]: is64 = false; littleEndian = true
            case [0xFE, 0xED, 0xFA, 0xCE]: is64 = false; littleEndian = false
            case [0xCF, 0xFA, 0xED, 0xFE]: is64 = true; littleEndian = true
            case [0xFE, 0xED, 0xFA, 0xCF]: is64 = true; littleEndian = false
            default: continue
            }
            guard let commandCount = readU32(at: slice.offset + 16, littleEndian: littleEndian),
                  commandCount <= 4096 else {
                continue
            }
            let sliceEnd = min(bytes.count, slice.offset + slice.size)
            var cmdOffset = slice.offset + (is64 ? 32 : 28)
            for _ in 0..<Int(commandCount) {
                guard cmdOffset + 8 <= sliceEnd,
                      let cmd = readU32(at: cmdOffset, littleEndian: littleEndian),
                      let cmdSizeValue = readU32(at: cmdOffset + 4, littleEndian: littleEndian) else {
                    break
                }
                let cmdSize = Int(cmdSizeValue)
                guard cmdSize >= 8, cmdOffset + cmdSize <= sliceEnd else {
                    break
                }
                if dependencyCommands.contains(cmd), cmdSize >= 24,
                   let nameOffsetValue = readU32(at: cmdOffset + 8, littleEndian: littleEndian) {
                    let nameOffset = Int(nameOffsetValue)
                    if nameOffset >= 24, nameOffset < cmdSize {
                        let nameStart = cmdOffset + nameOffset
                        let nameLimit = cmdOffset + cmdSize
                        if let nulIndex = bytes[nameStart..<nameLimit].firstIndex(of: 0),
                           let path = String(bytes: Array(bytes[nameStart..<nulIndex]), encoding: .utf8),
                           isJailbreakHookEnginePath(path) {
                            // 字符串槽位可用长度，塞不下绝不写
                            let capacity = cmdSize - nameOffset
                            if longNameBytes.count + 1 <= capacity {
                                rewrites.append((offset: nameStart, capacity: capacity, oldPath: path, newName: longNameBytes))
                            } else if shortNameBytes.count + 1 <= capacity {
                                rewrites.append((offset: nameStart, capacity: capacity, oldPath: path, newName: shortNameBytes))
                            } else {
                                NSLog("%@", "[LC] Hook 引擎依赖槽位不足，跳过改写: \(path) (槽位 \(capacity)，需要 \(shortNameBytes.count + 1)) in \(fileURL.lastPathComponent)")
                            }
                        }
                    }
                }
                cmdOffset += cmdSize
            }
        }

        guard !rewrites.isEmpty else {
            return false
        }
        // 原地写：新串 + 零填充整个槽位，其余字节不动
        do {
            let handle = try FileHandle(forUpdating: fileURL)
            defer { try? handle.close() }
            var rewritten = false
            for rewrite in rewrites {
                var payload = rewrite.newName
                payload.append(contentsOf: [UInt8](repeating: 0, count: rewrite.capacity - rewrite.newName.count))
                do {
                    try handle.seek(toOffset: UInt64(rewrite.offset))
                    try handle.write(contentsOf: Data(payload))
                    rewritten = true
                    NSLog("%@", "[LC] 已改写 Hook 引擎依赖: \(rewrite.oldPath) -> \(String(bytes: rewrite.newName, encoding: .utf8) ?? "?") in \(fileURL.lastPathComponent)")
                } catch {
                    NSLog("%@", "[LC] 改写 Hook 引擎依赖失败: \(rewrite.oldPath) in \(fileURL.lastPathComponent) \(error)")
                }
            }
            return rewritten
        } catch {
            NSLog("%@", "[LC] 打开插件文件写入失败，跳过 Hook 引擎依赖改写: \(fileURL.path) \(error)")
            return false
        }
    }

    private static func authenticateUser(completion: @escaping (Bool, Error?) -> Void) {
        // Create a context for authentication
        let context = LAContext()
        var error: NSError?

        // Check if the device supports biometric authentication
        if context.canEvaluatePolicy(.deviceOwnerAuthentication, error: &error) {
            // Determine the reason for the authentication request
            let reason = "lc.utils.requireAuthentication".loc

            // Evaluate the authentication policy
            context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: reason) { success, evaluationError in
                DispatchQueue.main.async {
                    if success {
                        // Authentication successful
                        completion(true, nil)
                    } else {
                        if let evaluationError = evaluationError as? LAError, evaluationError.code == LAError.userCancel || evaluationError.code == LAError.appCancel {
                            completion(false, nil)
                        } else {
                            // Authentication failed
                            completion(false, evaluationError)
                        }

                    }
                }
            }
        } else {
            // Biometric authentication is not available
            DispatchQueue.main.async {
                if let evaluationError = error as? LAError, evaluationError.code == LAError.passcodeNotSet {
                    // No passcode set, we also define this as successful Authentication
                    completion(true, nil)
                } else {
                    completion(false, error)
                }

            }
        }
    }
    
    public static func authenticateUser() async throws -> Bool {
        if DataManager.shared.model.isHiddenAppUnlocked {
            return true
        }
        
        var success = false
        var error : Error? = nil
        await withUnsafeContinuation { c in
            LCUtils.authenticateUser { success1, error1 in
                success = success1
                error = error1
                c.resume()
            }
        }
        if let error = error {
            throw error
        }
        if !success {
            return false
        }
        DispatchQueue.main.async {
            DataManager.shared.model.isHiddenAppUnlocked = true
        }
        return true
    }
    
    public static func getStoreName() -> String {
        switch LCUtils.store() {
        case .AltStore:
            return "AltStore"
        case .SideStore:
            return "SideStore"
        case .ADP:
            return "ADP"
        default:
            return "Unknown Store"
        }
    }
    
    public static func removeAppKeychain(dataUUID label: String) {
        [kSecClassGenericPassword, kSecClassInternetPassword, kSecClassCertificate, kSecClassKey, kSecClassIdentity].forEach {
          let status = SecItemDelete([
            kSecClass as String: $0,
            "alis": label,
          ] as CFDictionary)
          if status != errSecSuccess && status != errSecItemNotFound {
              //Error while removing class $0
              NSLog("[LC] Failed to find keychain items: \(status)")
          }
        }
    }
    
    public static func forEachInstalledLC(isFree: Bool, block: (String, inout Bool) -> Void) {
        for scheme in LCSharedUtils.lcUrlSchemes() {
            if scheme == UserDefaults.lcAppUrlScheme() {
                continue
            }
            
            // Check if the app is installed
            guard let url = URL(string: "\(scheme)://"),
                  UIApplication.shared.canOpenURL(url) else {
                continue
            }
            
            // Check shared utility logic
            if isFree && LCSharedUtils.isLCScheme(inUse: scheme) {
                continue
            }
            
            var shouldBreak = false
            block(scheme, &shouldBreak)
            
            if shouldBreak {
                break
            }
        }
    }
    
    public static func askForJIT(withScript script: String? = nil, appName: String? = nil, classicMode: UInt = 0, onServerMessage: ((String) -> Void)? = nil) async -> Bool {
        // if LiveContainer is installed by TrollStore
        let tsPath = "\(Bundle.main.bundlePath)/../_TrollStore"
        if (access((tsPath as NSString).utf8String, 0) == 0) {
            LCSharedUtils.launchToGuestApp(withClassicMode: classicMode)
            return true
        }
        
        guard let groupUserDefaults = UserDefaults(suiteName: LCSharedUtils.appGroupID()),
              let jitEnabler = JITEnablerType(rawValue: groupUserDefaults.integer(forKey: "LCJITEnablerType")) else {
            return false
        }
        
        if(jitEnabler == .SideJITServer){
            guard
                  let sideJITServerAddress = groupUserDefaults.string(forKey: "LCSideJITServerAddress"),
                  let deviceUDID = groupUserDefaults.string(forKey: "LCDeviceUDID"),
                  !sideJITServerAddress.isEmpty && !deviceUDID.isEmpty else {
                return false
            }
            
            onServerMessage?("Please make sure the VPN is connected if the server is not in your local network.")
            
            do {
                let launchJITUrlStr = "\(sideJITServerAddress)/\(deviceUDID)/\(Bundle.main.bundleIdentifier ?? "")"
                guard let launchJITUrl = URL(string: launchJITUrlStr) else { return false }
                let session = URLSession.shared
                
                onServerMessage?("Contacting SideJITServer at \(sideJITServerAddress)...")
                let request = URLRequest(url: launchJITUrl)
                let (data, _) = try await session.data(for: request)
                onServerMessage?(String(decoding: data, as: UTF8.self))
                
            } catch {
                onServerMessage?("Failed to contact SideJITServer: \(error)")
            }
            
            return false
        } else if (jitEnabler == .JITStreamerEBLegacy) {
            var JITStresmerEBAddress = groupUserDefaults.string(forKey: "LCSideJITServerAddress") ?? ""
            if JITStresmerEBAddress.isEmpty {
                JITStresmerEBAddress = "http://[fd00::]:9172"
            }
            
            onServerMessage?("Please make sure the VPN is connected if the server is not in your local network.")
            
            do {
                
                onServerMessage?("Contacting JitStreamer-EB server at \(JITStresmerEBAddress)...")
                
                let session = URLSession.shared
                let decoder = JSONDecoder()
                
                let mountStatusUrlStr = "\(JITStresmerEBAddress)/mount"
                guard let mountStatusUrl = URL(string: mountStatusUrlStr) else { return false }
                let mountRequest = URLRequest(url: mountStatusUrl)
                
                // check mount status
                onServerMessage?("Checking mount status...")
                let (mountData, _) = try await session.data(for: mountRequest)
                let mountResponseObj = try decoder.decode(JITStreamerEBMountResponse.self, from: mountData)
                guard mountResponseObj.ok else {
                    onServerMessage?(mountResponseObj.error ?? "Mounting failed with unknown error.")
                    return false
                }
                if mountResponseObj.mounting {
                    onServerMessage?("Your device is currently mounting the developer disk image. Leave your device on and connected. Once this finishes, you can run JitStreamer again.")
                    onServerMessage?("Check \(JITStresmerEBAddress)/mount_status for mounting status.")
                    if let mountStatusUrl = URL(string: "\(JITStresmerEBAddress)/mount_status") {
                        await UIApplication.shared.open(mountStatusUrl)
                    }
                    return false
                }
                
                // open safari to use /launch_app api
                if let mountStatusUrl = URL(string: "\(JITStresmerEBAddress)/launch_app/\(Bundle.main.bundleIdentifier!)") {
                    onServerMessage?("JIT acquisition will continue in the default browser.")
                    await UIApplication.shared.open(mountStatusUrl)
                }
                return false
                
                
            } catch {
                onServerMessage?("Failed to contact JitStreamer-EB server: \(error)")
            }
        } else if jitEnabler == .StosDebug || jitEnabler == .StosDebugLC {
            guard let appName else { onServerMessage?("Unable to get App Name, Please try again."); return false }
            var launchURLStr = "stosdebug://enableJIT?bundleId=\(Bundle.main.bundleIdentifier!)&appName=\(appName)"
            
            if let script = script, !script.isEmpty {
                launchURLStr += "&script=\(script)"
            }
            
            if jitEnabler == .StosDebugLC {
                let encodedStr = Data(launchURLStr.utf8).base64EncodedString()


                var appToLaunch: LCAppModel? = nil
                // find an app that can respond to stikjit://
                appLoop:
                for app in DataManager.shared.model.apps {
                    if let schemes = app.appInfo.urlSchemes() {
                        for scheme in schemes {
                            if let scheme = scheme as? String, scheme == "stosdebug" {
                                appToLaunch = app
                                break appLoop
                            }
                        }
                    }
                }
                guard let appToLaunch else {
                    onServerMessage?("StosDebug is not installed in LiveContainer.")
                    return false
                }
                
                if !appToLaunch.uiIsShared {
                    onServerMessage?("StosDebug is installed in LiveContainer, but is not a shared app. Convert it to a shared app to continue.")
                    return false
                }
                // check if stosdebug is already running
                var freeScheme = LCSharedUtils.getContainerUsingLCScheme(withFolderName: appToLaunch.uiDefaultDataFolder)
                
                if(freeScheme == nil) {
                    // if not, try to find a free lc
                    forEachInstalledLC(isFree: true) { scheme, shouldBreak in
                        freeScheme = scheme
                        shouldBreak = true
                    }
                }
                guard let freeScheme else {
                    onServerMessage?("No free LiveContainer is available. Please either: \n(1)close one, \n(2)install a new one, \n(3)choose another method to enable JIT.")
                    return false
                }
                
                let launchURL = URL(string: "\(freeScheme)://open-url?url=\(encodedStr)")!
                LCUtils.appGroupUserDefault.set(freeScheme, forKey: "LCLaunchExtensionScheme")
                LCUtils.appGroupUserDefault.set(appToLaunch.appInfo.relativeBundlePath, forKey: "LCLaunchExtensionBundleID")
                LCUtils.appGroupUserDefault.set(Date.now, forKey: "LCLaunchExtensionLaunchDate")
                onServerMessage?("JIT acquisition will continue in another LiveContainer.")
                
                await UIApplication.shared.open(launchURL)
            } else {
                onServerMessage?("JIT acquisition will continue in StosDebug.")
                
                await UIApplication.shared.open(URL(string: launchURLStr)!)
            }
            
        } else if jitEnabler == .StikJIT || jitEnabler == .StikJITLC {
            var launchURLStr = "stikjit://enable-jit?bundle-id=\(Bundle.main.bundleIdentifier!)"

            if let script = script, !script.isEmpty {
                launchURLStr += "&script-data=\(script)"
            }
            let launchURL : URL
            if jitEnabler == .StikJITLC {
                let encodedStr = Data(launchURLStr.utf8).base64EncodedString()


                var appToLaunch: LCAppModel? = nil
                // find an app that can respond to stikjit://
                appLoop:
                for app in DataManager.shared.model.apps {
                    if let schemes = app.appInfo.urlSchemes() {
                        for scheme in schemes {
                            if let scheme = scheme as? String, scheme == "stikjit" {
                                appToLaunch = app
                                break appLoop
                            }
                        }
                    }
                }
                guard let appToLaunch else {
                    onServerMessage?("StikDebug is not installed in LiveContainer.")
                    return false
                }
                
                if !appToLaunch.uiIsShared {
                    onServerMessage?("StikDebug is installed in LiveContainer, but is not a shared app. Convert it to a shared app to continue.")
                    return false
                }
                // check if stikdebug is already running
                var freeScheme = LCSharedUtils.getContainerUsingLCScheme(withFolderName: appToLaunch.uiDefaultDataFolder)
                
                if(freeScheme == nil) {
                    // if not, try to find a free lc
                    forEachInstalledLC(isFree: true) { scheme, shouldBreak in
                        freeScheme = scheme
                        shouldBreak = true
                    }
                }
                guard let freeScheme else {
                    onServerMessage?("No free LiveContainer is available. Please either: \n(1)close one, \n(2)install a new one, \n(3)choose another method to enable JIT.")
                    return false
                }
                
                launchURL = URL(string: "\(freeScheme)://open-url?url=\(encodedStr)")!
                LCUtils.appGroupUserDefault.set(freeScheme, forKey: "LCLaunchExtensionScheme")
                LCUtils.appGroupUserDefault.set(appToLaunch.appInfo.relativeBundlePath, forKey: "LCLaunchExtensionBundleID")
                LCUtils.appGroupUserDefault.set(Date.now, forKey: "LCLaunchExtensionLaunchDate")
                onServerMessage?("JIT acquisition will continue in another LiveContainer.")
                
            } else {
                launchURL = URL(string: launchURLStr)!
                onServerMessage?("JIT acquisition will continue in StikDebug.")
            }
            await UIApplication.shared.open(launchURL)
        } else if jitEnabler == .SideStore {
            onServerMessage?("JIT acquisition will continue in SideStore.")
            let launchURL = URL(string: "sidestore://enable-jit?bundle-id=\(Bundle.main.bundleIdentifier!)")!
            await UIApplication.shared.open(launchURL)
        }
        return false
    }

    static func moveFilesAtomicallyAfterPreflight(_ moves: [(URL, URL)]) throws {
        let fileManager = FileManager.default

        var seenSources = Set<URL>()
        var seenDestinations = Set<URL>()

        let normalizedMoves = moves.map { source, destination in
            (
                source.standardizedFileURL,
                destination.standardizedFileURL
            )
        }

        // MARK: - Preflight

        for (source, destination) in normalizedMoves {
            guard !source.path.isEmpty else {
                throw BatchMoveError.emptySource(source)
            }

            guard source != destination else {
                throw BatchMoveError.sourceEqualsDestination(source)
            }

            guard seenSources.insert(source).inserted else {
                throw BatchMoveError.duplicateSource(source)
            }
            
            guard fileManager.isWritableFile(atPath: source.deletingLastPathComponent().path) else {
                throw BatchMoveError.sourceParentIsNotWritable(source.deletingLastPathComponent())
            }

            guard seenDestinations.insert(destination).inserted else {
                throw BatchMoveError.duplicateDestination(destination)
            }

            var isDirectory: ObjCBool = false

            guard fileManager.fileExists(atPath: source.path, isDirectory: &isDirectory) else {
                throw BatchMoveError.sourceDoesNotExist(source)
            }

            do {
                _ = try source.checkResourceIsReachable()
            } catch {
                throw BatchMoveError.sourceIsNotReachable(source, underlying: error)
            }

            guard !fileManager.fileExists(atPath: destination.path) else {
                throw BatchMoveError.destinationAlreadyExists(destination)
            }

            let parent = destination.deletingLastPathComponent()

            var parentIsDirectory: ObjCBool = false
            guard fileManager.fileExists(atPath: parent.path, isDirectory: &parentIsDirectory) else {
                throw BatchMoveError.destinationParentDoesNotExist(parent)
            }

            guard parentIsDirectory.boolValue else {
                throw BatchMoveError.destinationParentIsNotDirectory(parent)
            }

            guard fileManager.isWritableFile(atPath: parent.path) else {
                throw BatchMoveError.destinationParentIsNotWritable(parent)
            }

            if isDirectory.boolValue {
                let sourcePath = source.path.hasSuffix("/") ? source.path : source.path + "/"
                let destinationPath = destination.path.hasSuffix("/") ? destination.path : destination.path + "/"

                if destinationPath.hasPrefix(sourcePath) {
                    throw BatchMoveError.moveWouldPlaceDirectoryInsideItself(
                        source: source,
                        destination: destination
                    )
                }
            }
        }

        // MARK: - Execute only after all preflight checks pass

        for (source, destination) in normalizedMoves {
            do {
                try fileManager.moveItem(at: source, to: destination)
            } catch {
                throw BatchMoveError.moveFailed(
                    source: source,
                    destination: destination,
                    underlying: error
                )
            }
        }
    }
    
    static func openSideStore(delegate: LCAppModelDelegate? = nil, urlStr: String? = nil) {
        let sideStoreApp = LCAppModel(appInfo: BuiltInSideStoreAppInfo.shared, delegate: delegate)
        
        Task {
            try await sideStoreApp.runApp(bundleIdOverride: "builtinSideStore", urlStr: urlStr)
        }
    }
}
