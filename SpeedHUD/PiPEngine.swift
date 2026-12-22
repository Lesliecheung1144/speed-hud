import AVFoundation
import AVKit
import UIKit

/// Minimal Picture-in-Picture HUD engine.
///
/// Renders one small black frame per second (down/up speed text) into an
/// AVSampleBufferDisplayLayer inside a video-call PiP controller. The
/// video-call route lets us request a small preferred content size and
/// avoids media playback controls.
/// A silent, mixed audio session keeps the process alive in the background
/// while PiP is active. The PiP window itself is opaque; the near-black
/// frame and wide-short aspect ratio keep its presence as small as possible.
final class PiPEngine: NSObject, ObservableObject {
    @Published var isPiPActive = false
    /// The user's manual switch. PiP stays on until this is turned off
    /// in the app, even if the system stops PiP when the window is tapped.
    @Published var isEnabled = false
    @Published var status = "未启动"
    @Published var downText = "↓ 0 B/s"
    @Published var upText = "↑ 0 B/s"
    @Published var fpsText = "-- Hz"
    @Published var interfacesText = ""
    @Published var debugText = "帧：0 · 图层：未知"

    /// Frame size fed to PiP. 12:1 is a flat top strip; white background
    /// with black text blends with light system UI since PiP is opaque.
    private let frameSize = CGSize(width: 1440, height: 120)

    private let sampleView = SampleBufferView()
    private let callViewController = AVPictureInPictureVideoCallViewController()
    private var displayLayer: AVSampleBufferDisplayLayer { sampleView.displayLayer }
    private var pipController: AVPictureInPictureController?
    private var sampler = NetworkSampler()
    private var timer: Timer?
    private var displayLink: CADisplayLink?
    private var displayFrameDurations: [Double] = []
    private var silentPlayer: AVAudioPlayer?
    private var frameIndex: Int64 = 0
    private var restartAttempts = 0

    var isSupported: Bool {
        AVPictureInPictureController.isPictureInPictureSupported()
    }

    private var readyForDisplayText: String {
        if #available(iOS 17.4, *) {
            return displayLayer.isReadyForDisplay ? "是" : "否"
        }
        return "未知"
    }

    private var layerStatusText: String {
        switch displayLayer.status {
        case .unknown:
            return "unknown"
        case .rendering:
            return "rendering"
        case .failed:
            if let error = displayLayer.error {
                return "failed(\(error.localizedDescription))"
            }
            return "failed"
        @unknown default:
            return "other"
        }
    }

    /// Attach the video-call PiP content to a small source view in the app.
    /// The source view is the animation/restore anchor; the HUD itself is
    /// a 12:1 flat strip.
    func attach(to view: UIView) {
        if sampleView.superview == nil {
            callViewController.preferredContentSize = CGSize(width: 360, height: 30)
            callViewController.view.backgroundColor = .white
            callViewController.view.isOpaque = true
            sampleView.backgroundColor = .white
            sampleView.layer.cornerRadius = 15
            sampleView.clipsToBounds = true
            sampleView.translatesAutoresizingMaskIntoConstraints = false
            callViewController.view.addSubview(sampleView)
            NSLayoutConstraint.activate([
                sampleView.leadingAnchor.constraint(equalTo: callViewController.view.leadingAnchor),
                sampleView.trailingAnchor.constraint(equalTo: callViewController.view.trailingAnchor),
                sampleView.topAnchor.constraint(equalTo: callViewController.view.topAnchor),
                sampleView.bottomAnchor.constraint(equalTo: callViewController.view.bottomAnchor)
            ])
            displayLayer.videoGravity = .resizeAspect
            displayLayer.contentsScale = UIScreen.main.scale
            displayLayer.backgroundColor = UIColor.white.cgColor
            displayLayer.isOpaque = true
        }
        if pipController == nil, isSupported {
            let source = AVPictureInPictureController.ContentSource(
                activeVideoCallSourceView: view,
                contentViewController: callViewController
            )
            let controller = AVPictureInPictureController(contentSource: source)
            controller.delegate = self
            // Manual start only: leaving the app must not open PiP unless
            // the user explicitly turned the HUD on.
            controller.canStartPictureInPictureAutomaticallyFromInline = false
            pipController = controller
        }
    }

    func start() {
        guard isSupported else {
            status = "此设备/环境不支持画中画"
            return
        }
        isEnabled = true
        restartAttempts = 0
        startInternal()
    }

    private func startInternal() {
        startAudioSession()
        displayLayer.flush()
        frameIndex = 0
        startSampling()
        // Feed a frame first so PiP has content when it opens.
        enqueueFrame()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
            guard let self, let controller = self.pipController else { return }
            if controller.isPictureInPicturePossible {
                controller.startPictureInPicture()
                self.status = "正在启动画中画…"
            } else {
                self.status = "画中画暂不可用（isPictureInPicturePossible = false）"
            }
        }
    }

    func stop() {
        isEnabled = false
        restartAttempts = 0
        pipController?.stopPictureInPicture()
        stopSampling()
        silentPlayer?.stop()
        status = "已停止"
    }

    // MARK: - Sampling

    private func startSampling() {
        startDisplayLink()
        guard timer == nil else { return }
        sampler = NetworkSampler()
        _ = sampler.sample()
        let timer = Timer(timeInterval: 1.0, repeats: true) { [weak self] _ in
            self?.tick()
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
        tick()
    }

    private func stopSampling() {
        timer?.invalidate()
        timer = nil
        displayLink?.invalidate()
        displayLink = nil
        displayFrameDurations = []
    }

    // Measures how often Core Animation presents frames for the whole
    // display while PiP is active. This is display refresh rate, not
    // another app's internal render FPS; device test will show whether
    // it tracks the foreground app or stays fixed/paused in background.
    private func startDisplayLink() {
        guard displayLink == nil else { return }
        let link = CADisplayLink(target: self, selector: #selector(displayLinkTick))
        link.preferredFrameRateRange = CAFrameRateRange(minimum: 10, maximum: 120, preferred: 120)
        link.add(to: .main, forMode: .common)
        displayLink = link
    }

    @objc private func displayLinkTick(_ link: CADisplayLink) {
        let duration = link.targetTimestamp - link.timestamp
        if duration > 0 {
            displayFrameDurations.append(duration)
        }
    }

    private func tick() {
        let reading = sampler.sample()
        downText = "↓ " + NetworkSampler.format(reading.downBytesPerSecond)
        upText = "↑ " + NetworkSampler.format(reading.upBytesPerSecond)
        interfacesText = reading.interfaces.joined(separator: ", ")
        if displayFrameDurations.isEmpty {
            fpsText = "-- Hz"
        } else {
            let sorted = displayFrameDurations.sorted()
            let median = sorted[sorted.count / 2]
            fpsText = "\(Int((1.0 / median).rounded())) Hz"
        }
        displayFrameDurations = []
        enqueueFrame()
        debugText = "帧：\(frameIndex) · 图层：\(layerStatusText) · 就绪：\(readyForDisplayText)"
    }

    // MARK: - Frame rendering

    private func enqueueFrame() {
        guard let pixelBuffer = renderPixelBuffer() else { return }
        var formatDescription: CMVideoFormatDescription?
        CMVideoFormatDescriptionCreateForImageBuffer(
            allocator: kCFAllocatorDefault,
            imageBuffer: pixelBuffer,
            formatDescriptionOut: &formatDescription
        )
        guard let formatDescription else { return }

        frameIndex += 1
        var timing = CMSampleTimingInfo(
            duration: CMTime(value: 1, timescale: 1),
            presentationTimeStamp: CMClockGetTime(CMClockGetHostTimeClock()),
            decodeTimeStamp: .invalid
        )
        var sampleBuffer: CMSampleBuffer?
        CMSampleBufferCreateReadyWithImageBuffer(
            allocator: kCFAllocatorDefault,
            imageBuffer: pixelBuffer,
            formatDescription: formatDescription,
            sampleTiming: &timing,
            sampleBufferOut: &sampleBuffer
        )
        guard let sampleBuffer else { return }
        // Without a control timebase, timestamps are interpreted on the
        // host clock. Mark every HUD frame for immediate display so a
        // stale or future timestamp cannot leave the layer black.
        if let attachments = CMSampleBufferGetSampleAttachmentsArray(
            sampleBuffer,
            createIfNecessary: true
        ), CFArrayGetCount(attachments) > 0 {
            let first = unsafeBitCast(
                CFArrayGetValueAtIndex(attachments, 0),
                to: CFMutableDictionary.self
            )
            CFDictionarySetValue(
                first,
                Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(),
                Unmanaged.passUnretained(kCFBooleanTrue).toOpaque()
            )
        }
        if displayLayer.status == .failed {
            displayLayer.flush()
        }
        displayLayer.enqueue(sampleBuffer)
    }

    private func renderPixelBuffer() -> CVPixelBuffer? {
        var pixelBuffer: CVPixelBuffer?
        // AVSampleBufferDisplayLayer expects CVPixelBuffers to be
        // IOSurface-backed; without this the layer can stay black and
        // never become ready for display.
        let attrs: [String: Any] = [
            kCVPixelBufferCGImageCompatibilityKey as String: true,
            kCVPixelBufferCGBitmapContextCompatibilityKey as String: true,
            kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any]()
        ]
        CVPixelBufferCreate(
            kCFAllocatorDefault,
            Int(frameSize.width),
            Int(frameSize.height),
            kCVPixelFormatType_32BGRA,
            attrs as CFDictionary,
            &pixelBuffer
        )
        guard let pixelBuffer else { return nil }
        CVPixelBufferLockBaseAddress(pixelBuffer, [])
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, []) }
        guard let context = CGContext(
            data: CVPixelBufferGetBaseAddress(pixelBuffer),
            width: Int(frameSize.width),
            height: Int(frameSize.height),
            bitsPerComponent: 8,
            bytesPerRow: CVPixelBufferGetBytesPerRow(pixelBuffer),
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue
                | CGBitmapInfo.byteOrder32Little.rawValue
        ) else { return nil }

        // CGContext origin is bottom-left; flip so text draws upright.
        context.translateBy(x: 0, y: frameSize.height)
        context.scaleBy(x: 1, y: -1)
        UIGraphicsPushContext(context)
        defer { UIGraphicsPopContext() }

        UIColor.white.setFill()
        UIRectFill(CGRect(origin: .zero, size: frameSize))

        let gap: CGFloat = 28
        var fontSize: CGFloat = 52
        var downAttrs: [NSAttributedString.Key: Any] = [:]
        var upAttrs: [NSAttributedString.Key: Any] = [:]
        var downSize = CGSize.zero
        var upSize = CGSize.zero
        var fpsSize = CGSize.zero
        repeat {
            let font = UIFont.monospacedDigitSystemFont(ofSize: fontSize, weight: .semibold)
            downAttrs = [
                .font: font,
                .foregroundColor: UIColor.black
            ]
            upAttrs = [
                .font: font,
                .foregroundColor: UIColor.black
            ]
            downSize = (downText as NSString).size(withAttributes: downAttrs)
            upSize = (upText as NSString).size(withAttributes: upAttrs)
            fpsSize = (fpsText as NSString).size(withAttributes: upAttrs)
            if downSize.width + upSize.width + fpsSize.width + gap * 2 <= frameSize.width - 48 || fontSize <= 36 {
                break
            }
            fontSize -= 2
        } while true
        let totalWidth = downSize.width + upSize.width + fpsSize.width + gap * 2
        let startX = max(24, (frameSize.width - totalWidth) / 2)
        let y = (frameSize.height - downSize.height) / 2
        (downText as NSString).draw(at: CGPoint(x: startX, y: y), withAttributes: downAttrs)
        (upText as NSString).draw(
            at: CGPoint(x: startX + downSize.width + gap, y: y),
            withAttributes: upAttrs
        )
        (fpsText as NSString).draw(
            at: CGPoint(x: startX + downSize.width + upSize.width + gap * 2, y: y),
            withAttributes: upAttrs
        )
        return pixelBuffer
    }

    // MARK: - Silent audio keep-alive

    private func startAudioSession() {
        let session = AVAudioSession.sharedInstance()
        try? session.setCategory(.playback, options: [.mixWithOthers])
        try? session.setActive(true)
        if silentPlayer == nil {
            silentPlayer = makeSilentPlayer()
        }
        silentPlayer?.numberOfLoops = -1
        silentPlayer?.volume = 0.01
        silentPlayer?.play()
    }

    private func makeSilentPlayer() -> AVAudioPlayer? {
        // 1 second of 8 kHz 16-bit mono silence, generated in memory.
        let sampleRate = 8000
        var data = Data()
        let byteCount = sampleRate * 2
        func appendLE32(_ value: UInt32) {
            var v = value.littleEndian
            data.append(Data(bytes: &v, count: 4))
        }
        func appendLE16(_ value: UInt16) {
            var v = value.littleEndian
            data.append(Data(bytes: &v, count: 2))
        }
        data.append("RIFF".data(using: .ascii)!)
        appendLE32(UInt32(36 + byteCount))
        data.append("WAVEfmt ".data(using: .ascii)!)
        appendLE32(16)
        appendLE16(1)
        appendLE16(1)
        appendLE32(UInt32(sampleRate))
        appendLE32(UInt32(sampleRate * 2))
        appendLE16(2)
        appendLE16(16)
        data.append("data".data(using: .ascii)!)
        appendLE32(UInt32(byteCount))
        data.append(Data(count: byteCount))
        return try? AVAudioPlayer(data: data)
    }
}

extension PiPEngine: AVPictureInPictureControllerDelegate {
    func pictureInPictureControllerDidStartPictureInPicture(
        _ pictureInPictureController: AVPictureInPictureController
    ) {
        DispatchQueue.main.async {
            self.isPiPActive = true
            self.restartAttempts = 0
            self.status = "画中画运行中，可切到其他 app"
        }
    }

    func pictureInPictureController(
        _ pictureInPictureController: AVPictureInPictureController,
        restoreUserInterfaceForPictureInPictureStopWithCompletionHandler completionHandler: @escaping (Bool) -> Void
    ) {
        // Tapping the PiP window returns to the app and the system stops
        // PiP. The manual switch remains on, so didStop restarts it.
        completionHandler(true)
    }

    func pictureInPictureControllerDidStopPictureInPicture(
        _ pictureInPictureController: AVPictureInPictureController
    ) {
        DispatchQueue.main.async {
            self.isPiPActive = false
            guard self.isEnabled else {
                self.status = "画中画已关闭"
                return
            }
            guard self.restartAttempts < 3 else {
                self.isEnabled = false
                self.stopSampling()
                self.silentPlayer?.stop()
                self.status = "画中画反复被系统关闭，已停止自动恢复"
                return
            }
            self.restartAttempts += 1
            self.status = "悬浮窗保持开启，正在恢复…"
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in
                guard let self, self.isEnabled, !self.isPiPActive else { return }
                self.startInternal()
            }
        }
    }

    func pictureInPictureController(
        _ pictureInPictureController: AVPictureInPictureController,
        failedToStartPictureInPictureWithError error: Error
    ) {
        DispatchQueue.main.async {
            self.isPiPActive = false
            self.isEnabled = false
            self.stopSampling()
            self.silentPlayer?.stop()
            self.status = "画中画启动失败：\(error.localizedDescription)"
        }
    }
}


private final class SampleBufferView: UIView {
    override class var layerClass: AnyClass {
        AVSampleBufferDisplayLayer.self
    }

    var displayLayer: AVSampleBufferDisplayLayer {
        layer as! AVSampleBufferDisplayLayer
    }
}
