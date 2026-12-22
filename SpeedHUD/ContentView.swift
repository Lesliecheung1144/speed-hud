import SwiftUI
import UIKit

struct ContentView: View {
    @StateObject private var engine = PiPEngine()

    var body: some View {
        VStack(spacing: 24) {
            Spacer()

            HStack(spacing: 18) {
                Text(engine.downText)
                Text(engine.upText)
                Text(engine.fpsText)
            }
            .font(.system(size: 20, weight: .semibold, design: .monospaced))
            .foregroundStyle(.black)
            .lineLimit(1)
            .minimumScaleFactor(0.7)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 14)
            .background(Color.white, in: RoundedRectangle(cornerRadius: 14))
            .overlay(
                RoundedRectangle(cornerRadius: 14)
                    .stroke(Color.black.opacity(0.08), lineWidth: 1)
            )
            .shadow(color: Color.black.opacity(0.08), radius: 8, y: 2)

            Text(engine.status)
                .font(.callout)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)

            Button(engine.isEnabled ? "关闭悬浮窗" : "开启悬浮窗") {
                if engine.isEnabled {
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
                HStack(spacing: 12) {
                    Text(engine.downText).foregroundStyle(.black)
                    Text(engine.upText).foregroundStyle(.black)
                    Text(engine.fpsText).foregroundStyle(.black)
                }
                .font(.system(size: 15, weight: .semibold, design: .monospaced))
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
        view.backgroundColor = .white
        view.layer.cornerRadius = 6
        view.clipsToBounds = true
        DispatchQueue.main.async {
            engine.attach(to: view)
        }
        return view
    }

    func updateUIView(_ uiView: UIView, context: Context) {}
}
