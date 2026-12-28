import CoreGraphics
import ScreenCaptureKit

@main
enum CaptureRegionTests {
    static func main() throws {
        let config = SCStreamConfiguration()
        for width in [12, 18, 31, 32, 48, 800] {
            let rect = CGRect(x: 100, y: 42, width: width, height: 600)
            try ScreenCaptureManager.setSourceRect(rect, on: config)
            precondition(config.sourceRect == rect)
        }
        let lastGood = config.sourceRect
        for rect in [CGRect.zero, .null, .infinite,
                     CGRect(x: 1, y: -2, width: 400, height: 600),
                     CGRect(x: 1, y: 2, width: -20, height: 600),
                     CGRect(x: CGFloat.nan, y: 2, width: 20, height: 600)] {
            do {
                try ScreenCaptureManager.setSourceRect(rect, on: config)
                preconditionFailure("Invalid crop accepted")
            } catch CaptureEngineError.invalidSourceRect {
                precondition(config.sourceRect == lastGood)
            }
        }
        print("ScreenCaptureKit narrow and invalid region tests passed")
    }
}
