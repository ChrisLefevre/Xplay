import AppKit
import Combine

/// Brightness and contrast. Deliberately a separate object from
/// `DisplaySettings`: the SwiftUI command tree observes that one, so if these
/// two lived there every slider movement would rebuild the menu bar mid-drag.
final class PictureSettings: ObservableObject {
    static let shared = PictureSettings()

    static let brightnessRange: ClosedRange<Float> = -0.35...0.35
    static let contrastRange: ClosedRange<Float> = 0.60...1.80

    /// Added to the signal after decoding; 0 leaves it untouched.
    @Published var brightness: Float {
        didSet { UserDefaults.standard.set(brightness, forKey: "XplayBrightness") }
    }
    /// Multiplies the signal about mid grey; 1 leaves it untouched.
    @Published var contrast: Float {
        didSet { UserDefaults.standard.set(contrast, forKey: "XplayContrast") }
    }

    private init() {
        let defaults = UserDefaults.standard
        brightness = defaults.object(forKey: "XplayBrightness") as? Float ?? 0
        contrast = defaults.object(forKey: "XplayContrast") as? Float ?? 1
    }

    func reset() {
        brightness = 0
        contrast = 1
    }

    var isAdjusted: Bool { brightness != 0 || contrast != 1 }
}

/// A labelled slider that reports every intermediate value, so the picture
/// tracks the drag rather than jumping when it is released.
///
/// Menu item views are handed the menu's full width, which is set by its
/// widest ordinary item, so the geometry is done in `layout()` against the
/// current bounds. Fixed frames left the labels out of line with the menu's
/// text and ran the slider track into the menu's edges.
final class SliderRow: NSView {
    /// Where AppKit puts an ordinary menu item's title, measured on screen at
    /// 16.5 pt. `NSTextField` adds about 3 pt of glyph padding and `NSSlider`
    /// about 0.5 pt of track inset, so the frames are offset to compensate
    /// rather than all starting at the same x.
    private static let titleInset: CGFloat = 16.5
    private static let captionPadding: CGFloat = 3
    private static let sliderPadding: CGFloat = 0.5
    private static let trailingInset: CGFloat = 18

    private let caption = NSTextField(labelWithString: "")
    private let readout = NSTextField(labelWithString: "")
    private let slider = NSSlider()
    private let format: (Float) -> String
    private let onChange: (Float) -> Void

    init(title: String,
         range: ClosedRange<Float>,
         value: Float,
         format: @escaping (Float) -> String,
         onChange: @escaping (Float) -> Void) {
        self.format = format
        self.onChange = onChange
        super.init(frame: NSRect(x: 0, y: 0, width: 260, height: 46))
        autoresizingMask = [.width]

        caption.stringValue = title
        caption.font = .menuFont(ofSize: 0)
        caption.textColor = .labelColor
        addSubview(caption)

        readout.font = .monospacedDigitSystemFont(ofSize: NSFont.smallSystemFontSize,
                                                  weight: .regular)
        readout.textColor = .secondaryLabelColor
        readout.alignment = .right
        addSubview(readout)

        slider.minValue = Double(range.lowerBound)
        slider.maxValue = Double(range.upperBound)
        slider.floatValue = value
        slider.isContinuous = true
        slider.controlSize = .small
        slider.target = self
        slider.action = #selector(sliderMoved)
        addSubview(slider)

        refresh(value)
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    override func layout() {
        super.layout()
        let content = max(bounds.width - Self.titleInset - Self.trailingInset, 120)
        let captionHeight: CGFloat = 16
        let captionY = bounds.height - captionHeight - 6
        let readoutWidth: CGFloat = 62

        caption.frame = NSRect(x: Self.titleInset - Self.captionPadding, y: captionY,
                               width: content - readoutWidth - 8, height: captionHeight)
        readout.frame = NSRect(x: Self.titleInset + content - readoutWidth, y: captionY,
                               width: readoutWidth, height: captionHeight)
        slider.frame = NSRect(x: Self.titleInset - Self.sliderPadding, y: 6,
                              width: content, height: 18)
    }

    @objc private func sliderMoved() {
        let value = slider.floatValue
        readout.stringValue = format(value)
        onChange(value)
    }

    /// Reflects a change made elsewhere, such as Reset.
    func refresh(_ value: Float) {
        if slider.floatValue != value { slider.floatValue = value }
        readout.stringValue = format(value)
    }
}
