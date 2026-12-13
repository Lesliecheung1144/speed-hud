import SwiftUI
import UIKit

struct ContentView: View {
    @StateObject private var engine = PiPEngine()

    var body: some View {
        VStack(spacing: 24) {
            Spacer()

            VStack(spacing: 8) {
                Text(engine.downText)
                    .font(.system(size: 34, weight: .semibold, design: .monospaced))
                    .foregroundStyle(.green)
                Text(engine.upText)
                    .font(.system(size: 34, weight: .semibold, design: .monospaced))
                    .foregroundStyle(.blue)
            }
            .padding(.horizontal, 28)
            .padding(.vertical, 20)
            .background(Color.black, in: RoundedRectangle(cornerRadius: 16))

            Text(engine.status)
                .font(.callout)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)

            if !engine.interfacesText.isEmpty {
                Text("接口：\(engine.interfacesText)")
                    .font(.caption)
                    .foregroundStyle(.tertiary)
            }

            Text(engine.debugText)
                .font(.caption2)
                .foregroundStyle(.tertiary)
                .multilineTextAlignment(.center)

            Button(engine.isPiPActive ? "关闭悬浮窗" : "开启悬浮窗") {
                if engine.isPiPActive {
                    engine.stop()
                } else {
                    engine.start()
                }
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)

            Text("开启后切到其他 app，悬浮窗会留在屏幕上。\n拖动可贴边，拖到屏幕边缘可暂时隐藏。")
                .font(.footnote)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)

            Spacer()

            // Source anchor for video-call PiP; kept tiny at the bottom.
            ZStack {
                PiPHostView(engine: engine)
                HStack(spacing: 10) {
                    Text(engine.downText).foregroundStyle(.green)
                    Text(engine.upText).foregroundStyle(.blue)
                }
                .font(.system(size: 11, weight: .semibold, design: .monospaced))
                .lineLimit(1)
                .minimumScaleFactor(0.7)
            }
            .frame(width: 340, height: 28.3)
        }
        .padding()
    }
}

private struct PiPHostView: UIViewRepresentable {
    let engine: PiPEngine

    func makeUIView(context: Context) -> UIView {
        let view = UIView()
        view.backgroundColor = .black
        view.layer.cornerRadius = 6
        view.clipsToBounds = true
        DispatchQueue.main.async {
            engine.attach(to: view)
        }
        return view
    }

    func updateUIView(_ uiView: UIView, context: Context) {}
}
