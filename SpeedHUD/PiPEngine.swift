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
    @Published var status = "未启动"
    @Published var downText = "↓ 0 B/s"
    @Published var upText = "↑ 0 B/s"
    @Published var interfacesText = ""
    @Published var debugText = "帧：0 · 图层：未知"

    /// Frame size fed to PiP. Wide and short, TrollSpeed-strip-like.
    /// The system decides the actual on-screen size; aspect ratio is what
    /// we control. 4:1 keeps the window a thin strip.
    private let frameSize = CGSize(width: 516, height: 120)

    private let sampleView = SampleBufferView()
    private let callViewController = AVPictureInPictureVideoCallViewController()
    private var displayLayer: AVSampleBufferDisplayLayer { sampleView.displayLayer }
    private var pipController: AVPictureInPictureController?
    private var sampler = NetworkSampler()
    private var timer: Timer?
    private var silentPlayer: AVAudioPlayer?
    private var frameIndex: Int64 = 0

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
    /// The source view is the animation/restore anchor; the actual HUD
    /// frames live in a Dynamic Island-length pill centered in a 12:1 PiP strip.
    func attach(to view: UIView) {
        if sampleView.superview == nil {
            callViewController.preferredContentSize = CGSize(width: 360, height: 30)
            callViewController.view.backgroundColor = .clear
            callViewController.view.isOpaque = false
            sampleView.backgroundColor = .black
            sampleView.layer.cornerRadius = 15
            sampleView.clipsToBounds = true
            sampleView.translatesAutoresizingMaskIntoConstraints = false
            callViewController.view.addSubview(sampleView)
            // The system PiP window stays near full width at 12:1, so keep
            // only a centered pill about as long as Dynamic Island
            // (~126 pt on iPhone 14 Pro) and leave the sides clear.
            NSLayoutConstraint.activate([
                sampleView.centerXAnchor.constraint(equalTo: callViewController.view.centerXAnchor),
                sampleView.widthAnchor.constraint(
                    equalTo: callViewController.view.widthAnchor,
                    multiplier: 0.35
                ),
                sampleView.topAnchor.constraint(equalTo: callViewController.view.topAnchor),
                sampleView.bottomAnchor.constraint(equalTo: callViewController.view.bottomAnchor)
            ])
            displayLayer.videoGravity = .resizeAspect
            displayLayer.contentsScale = UIScreen.main.scale
            displayLayer.backgroundColor = UIColor.black.cgColor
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
        pipController?.stopPictureInPicture()
        stopSampling()
        silentPlayer?.stop()
        status = "已停止"
    }

    // MARK: - Sampling

    private func startSampling() {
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
    }

    private func tick() {
        let reading = sampler.sample()
        downText = "↓ " + NetworkSampler.format(reading.downBytesPerSecond)
        upText = "↑ " + NetworkSampler.format(reading.upBytesPerSecond)
        interfacesText = reading.interfaces.joined(separator: ", ")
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

        UIColor.black.setFill()
        UIRectFill(CGRect(origin: .zero, size: frameSize))

        let gap: CGFloat = 24
        var fontSize: CGFloat = 46
        var downAttrs: [NSAttributedString.Key: Any] = [:]
        var upAttrs: [NSAttributedString.Key: Any] = [:]
        var downSize = CGSize.zero
        var upSize = CGSize.zero
        repeat {
            let font = UIFont.monospacedDigitSystemFont(ofSize: fontSize, weight: .semibold)
            downAttrs = [
                .font: font,
                .foregroundColor: UIColor(red: 0.35, green: 0.95, blue: 0.55, alpha: 1)
            ]
            upAttrs = [
                .font: font,
                .foregroundColor: UIColor(red: 0.45, green: 0.75, blue: 1.0, alpha: 1)
            ]
            downSize = (downText as NSString).size(withAttributes: downAttrs)
            upSize = (upText as NSString).size(withAttributes: upAttrs)
            if downSize.width + gap + upSize.width <= frameSize.width - 24 || fontSize <= 34 {
                break
            }
            fontSize -= 2
        } while true
        let totalWidth = downSize.width + gap + upSize.width
        let startX = max(12, (frameSize.width - totalWidth) / 2)
        let y = (frameSize.height - downSize.height) / 2
        (downText as NSString).draw(at: CGPoint(x: startX, y: y), withAttributes: downAttrs)
        (upText as NSString).draw(
            at: CGPoint(x: startX + downSize.width + gap, y: y),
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
            self.status = "画中画运行中，可切到其他 app"
        }
    }

    func pictureInPictureControllerDidStopPictureInPicture(
        _ pictureInPictureController: AVPictureInPictureController
    ) {
        DispatchQueue.main.async {
            self.isPiPActive = false
            self.status = "画中画已关闭"
        }
    }

    func pictureInPictureController(
        _ pictureInPictureController: AVPictureInPictureController,
        failedToStartPictureInPictureWithError error: Error
    ) {
        DispatchQueue.main.async {
            self.isPiPActive = false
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
