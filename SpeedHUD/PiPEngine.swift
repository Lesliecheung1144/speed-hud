import AVFoundation
import AVKit
import UIKit

/// Minimal Picture-in-Picture HUD engine.
///
/// Renders one small black frame per second (down/up speed text) into an
/// AVSampleBufferDisplayLayer and shows it via AVPictureInPictureController.
/// A silent, mixed audio session keeps the process alive in the background
/// while PiP is active. The PiP window itself is opaque; the near-black
/// frame and wide-short aspect ratio keep its presence as small as possible.
final class PiPEngine: NSObject, ObservableObject {
    @Published var isPiPActive = false
    @Published var status = "未启动"
    @Published var downText = "↓ 0 B/s"
    @Published var upText = "↑ 0 B/s"
    @Published var interfacesText = ""

    /// Frame size fed to PiP. Wide and short, TrollSpeed-strip-like.
    /// The system decides the actual on-screen size; aspect ratio is what
    /// we control. 4:1 keeps the window a thin strip.
    private let frameSize = CGSize(width: 480, height: 120)

    private let displayLayer = AVSampleBufferDisplayLayer()
    private var pipController: AVPictureInPictureController?
    private var sampler = NetworkSampler()
    private var timer: Timer?
    private var silentPlayer: AVAudioPlayer?
    private var frameIndex: Int64 = 0

    var isSupported: Bool {
        AVPictureInPictureController.isPictureInPictureSupported()
    }

    /// Attach the display layer to a host view. PiP requires the layer to be
    /// in a view hierarchy when it starts.
    func attach(to view: UIView) {
        if displayLayer.superlayer == nil {
            displayLayer.frame = CGRect(x: 0, y: 0, width: frameSize.width, height: frameSize.height)
            displayLayer.videoGravity = .resizeAspectFill
            displayLayer.backgroundColor = UIColor.black.cgColor
            displayLayer.isOpaque = true
            view.layer.addSublayer(displayLayer)
        }
        if pipController == nil, isSupported {
            let source = AVPictureInPictureController.ContentSource(
                sampleBufferDisplayLayer: displayLayer,
                playbackDelegate: self
            )
            let controller = AVPictureInPictureController(contentSource: source)
            controller.delegate = self
            controller.requiresLinearPlayback = true
            controller.canStartPictureInPictureAutomaticallyFromInline = true
            pipController = controller
        }
    }

    func start() {
        guard isSupported else {
            status = "此设备/环境不支持画中画"
            return
        }
        startAudioSession()
        startSampling()
        // Feed a few frames first so PiP has content when it opens.
        for _ in 0..<3 { enqueueFrame() }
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
            presentationTimeStamp: CMTime(value: frameIndex, timescale: 1),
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
        if displayLayer.status == .failed {
            displayLayer.flush()
        }
        displayLayer.enqueue(sampleBuffer)
    }

    private func renderPixelBuffer() -> CVPixelBuffer? {
        var pixelBuffer: CVPixelBuffer?
        let attrs: [String: Any] = [
            kCVPixelBufferCGImageCompatibilityKey as String: true,
            kCVPixelBufferCGBitmapContextCompatibilityKey as String: true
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

        let font = UIFont.monospacedDigitSystemFont(ofSize: 44, weight: .semibold)
        let downAttrs: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: UIColor(red: 0.35, green: 0.95, blue: 0.55, alpha: 1)
        ]
        let upAttrs: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: UIColor(red: 0.45, green: 0.75, blue: 1.0, alpha: 1)
        ]
        let downSize = (downText as NSString).size(withAttributes: downAttrs)
        let upSize = (upText as NSString).size(withAttributes: upAttrs)
        let totalWidth = downSize.width + 36 + upSize.width
        let startX = max(8, (frameSize.width - totalWidth) / 2)
        let y = (frameSize.height - downSize.height) / 2
        (downText as NSString).draw(at: CGPoint(x: startX, y: y), withAttributes: downAttrs)
        (upText as NSString).draw(
            at: CGPoint(x: startX + downSize.width + 36, y: y),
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

extension PiPEngine: AVPictureInPictureSampleBufferPlaybackDelegate {
    func pictureInPictureController(
        _ pictureInPictureController: AVPictureInPictureController,
        setPlaying playing: Bool
    ) {}

    func pictureInPictureControllerTimeRangeForPlayback(
        _ pictureInPictureController: AVPictureInPictureController
    ) -> CMTimeRange {
        CMTimeRange(start: .negativeInfinity, duration: .positiveInfinity)
    }

    func pictureInPictureControllerIsPlaybackPaused(
        _ pictureInPictureController: AVPictureInPictureController
    ) -> Bool {
        false
    }

    func pictureInPictureController(
        _ pictureInPictureController: AVPictureInPictureController,
        didTransitionToRenderSize newRenderSize: CMVideoDimensions
    ) {}

    func pictureInPictureController(
        _ pictureInPictureController: AVPictureInPictureController,
        skipByInterval skipInterval: CMTime,
        completion completionHandler: @escaping () -> Void
    ) {
        completionHandler()
    }

    func pictureInPictureControllerShouldProhibitBackgroundAudioPlayback(
        _ pictureInPictureController: AVPictureInPictureController
    ) -> Bool {
        false
    }
}
