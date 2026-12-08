import AppKit

struct QueryToolbarTab: Decodable, Equatable {
    let id: String
    let title: String
    let active: Bool
    let busy: Bool
    let hasResults: Bool
}

final class QueryToolbarTabs: NSView {
    enum Action: String {
        case add, select, close
    }

    var onAction: ((Action, String) -> Void)?
    private let scroller = NSScrollView()
    private let row = NSStackView()
    private let addButton = NSButton()
    private var tabs: [QueryToolbarTab] = []
    private var maximumWidth: CGFloat = 650
    private var revealActive = false
    private let addButtonWidth: CGFloat = 27

    override var intrinsicContentSize: NSSize {
        NSSize(width: min(maximumWidth, row.frame.width + addButtonWidth), height: 28)
    }

    init() {
        super.init(frame: NSRect(x: 0, y: 0, width: 119, height: 28))
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 4
        scroller.drawsBackground = false
        scroller.borderType = .noBorder
        scroller.hasHorizontalScroller = true
        scroller.scrollerStyle = .overlay
        scroller.autohidesScrollers = true
        scroller.documentView = row
        scroller.setAccessibilityLabel("Queries")
        addSubview(scroller)

        addButton.isBordered = false
        if #available(macOS 11, *) {
            addButton.image = NSImage(systemSymbolName: "plus", accessibilityDescription: "New Query Tab")
        } else {
            addButton.title = "+"
        }
        addButton.toolTip = "New Query Tab (⌘T)"
        addButton.setAccessibilityLabel("New Query Tab")
        addButton.target = self
        addButton.action = #selector(addTab)
        addSubview(addButton)
    }

    required init?(coder: NSCoder) { nil }

    func fit(windowWidth: CGFloat) {
        let next = max(230, min(650, windowWidth - 360))
        guard next != maximumWidth else { return }
        maximumWidth = next
        invalidateIntrinsicContentSize()
    }

    override func layout() {
        super.layout()
        let tabWidth = max(0, bounds.width - addButtonWidth)
        scroller.frame = NSRect(x: 0, y: 0, width: tabWidth, height: bounds.height)
        addButton.frame = NSRect(x: tabWidth, y: 0, width: addButtonWidth, height: bounds.height)
        if revealActive, tabWidth > 0, let index = tabs.firstIndex(where: \.active) {
            revealActive = false
            row.scrollToVisible(row.arrangedSubviews[index].frame)
        }
    }

    func update(_ next: [QueryToolbarTab]) {
        guard tabs != next else { return }
        let activeChanged = tabs.first(where: \.active)?.id != next.first(where: \.active)?.id
        tabs = next
        for view in row.arrangedSubviews { view.removeFromSuperview() }
        for (index, tab) in tabs.enumerated() {
            let item = NSBox()
            item.boxType = .custom
            item.borderWidth = 0
            item.cornerRadius = 6
            item.contentViewMargins = NSSize(width: 4, height: 0)
            item.fillColor = tab.active ? NSColor.selectedControlColor : .clear
            item.translatesAutoresizingMaskIntoConstraints = false
            item.widthAnchor.constraint(greaterThanOrEqualToConstant: 92).isActive = true
            item.heightAnchor.constraint(equalToConstant: 24).isActive = true

            let choose = NSButton(title: tab.title, target: self, action: #selector(selectTab(_:)))
            choose.tag = index
            choose.isBordered = false
            choose.font = .systemFont(ofSize: 12, weight: tab.active ? .semibold : .regular)
            choose.lineBreakMode = .byTruncatingTail
            choose.setAccessibilityRole(.radioButton)
            choose.setAccessibilityLabel(tab.title)
            choose.setAccessibilityValue(tab.active ? 1 : 0)
            if tab.busy {
                choose.toolTip = "\(tab.title) — Working"
                choose.setAccessibilityHelp("Working")
                if #available(macOS 11, *) {
                    choose.image = NSImage(systemSymbolName: "clock", accessibilityDescription: nil)
                    choose.imagePosition = .imageLeft
                }
            } else if tab.hasResults {
                choose.setAccessibilityHelp("Results available")
            }

            let close = NSButton(title: "×", target: self, action: #selector(closeTab(_:)))
            close.tag = index
            close.isBordered = false
            close.font = .systemFont(ofSize: 13, weight: .medium)
            close.toolTip = "Close \(tab.title)"
            close.setAccessibilityLabel("Close \(tab.title)")
            close.widthAnchor.constraint(equalToConstant: 18).isActive = true

            let controls = NSStackView(views: [choose, close])
            controls.orientation = .horizontal
            controls.alignment = .centerY
            controls.spacing = 2
            controls.translatesAutoresizingMaskIntoConstraints = false
            if let content = item.contentView {
                content.addSubview(controls)
                NSLayoutConstraint.activate([
                    controls.leadingAnchor.constraint(equalTo: content.leadingAnchor),
                    controls.trailingAnchor.constraint(equalTo: content.trailingAnchor),
                    controls.centerYAnchor.constraint(equalTo: content.centerYAnchor),
                ])
            }
            row.addArrangedSubview(item)
        }

        row.setFrameSize(NSSize(width: row.fittingSize.width, height: 28))
        row.layoutSubtreeIfNeeded()
        revealActive = revealActive || activeChanged
        invalidateIntrinsicContentSize()
        needsLayout = true
    }

    @objc private func addTab() { onAction?(.add, "") }
    @objc private func selectTab(_ sender: NSButton) { onAction?(.select, tabs[sender.tag].id) }
    @objc private func closeTab(_ sender: NSButton) { onAction?(.close, tabs[sender.tag].id) }
}
