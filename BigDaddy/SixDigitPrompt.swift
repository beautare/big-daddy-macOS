import AppKit

/// 输入 6 位数字的弹窗：安全退出、关闭开机自启、关闭崩溃恢复和输入绑定码共用。
///
/// 核对在弹窗里完成：不通过就在原处说明原因、直接重输，不会关掉窗口让人回菜单从头再点一遍。
/// 只能从菜单动作直接调起——从主 actor 任务里调起时，弹窗期间主队列不排空，核对结果送不回界面
/// （机制见 AppDelegate.showDeviceBindCode）。
@MainActor
final class SixDigitPrompt: NSObject, NSTextFieldDelegate {
    /// 没通过时告诉使用者的话。
    struct Problem {
        let message: String
        /// 问题不在这几位数字上（例如没连上网）：留着，再按一次就行
        var keepsDigits = false
    }

    static let length = 6

    private let alert = NSAlert()
    private let submit: (String) async -> Problem?
    private let busyText: String
    private var fields: [NSTextField] = []
    /// 每格最后一次合法输入，用于在误敲字母时还原
    private var values = Array(repeating: "", count: SixDigitPrompt.length)
    private let statusLabel = NSTextField(wrappingLabelWithString: "")
    private var submission: Task<Void, Never>?

    init(
        title: String, message: String, confirmTitle: String, busyText: String, icon: NSImage,
        header: NSView? = nil, submit: @escaping (String) async -> Problem?
    ) {
        self.submit = submit
        self.busyText = busyText
        super.init()
        alert.messageText = title
        alert.informativeText = message
        alert.icon = icon
        let confirm = alert.addButton(withTitle: confirmTitle)
        confirm.target = self
        confirm.action = #selector(confirmPressed)
        confirm.isEnabled = false
        alert.addButton(withTitle: Localization.string(zh: "取消", en: "Cancel"))
        alert.accessoryView = makeAccessory(header: header)
    }

    /// 显示弹窗；核对通过返回 true，点取消返回 false。
    func run() -> Bool {
        // NSAlert 展示时会把焦点放到默认按钮上，等它进入模态循环再抢回第一格，打开就能直接输入
        DispatchQueue.main.async { [self] in alert.window.makeFirstResponder(fields[0]) }
        let accepted = alert.runModal() == .OK
        submission?.cancel()
        return accepted
    }

    /// 取出文本里的数字：全角数字转成半角，空格、短横线和其他字符都忽略。
    static func digits(in text: String) -> String {
        text.unicodeScalars
            .filter { $0.properties.numericType == .decimal }
            .map { String(Int($0.properties.numericValue!)) }
            .joined()
    }

    // MARK: - 核对

    @objc private func confirmPressed() {
        let code = values.joined()
        guard code.count == Self.length, submission == nil else { return }
        statusLabel.stringValue = busyText
        statusLabel.textColor = .secondaryLabelColor
        setInputEnabled(false)
        submission = Task { [self] in
            let problem = await submit(code)
            guard !Task.isCancelled else { return }
            submission = nil
            if let problem { show(problem) } else { finish() }
        }
    }

    private func show(_ problem: Problem) {
        setInputEnabled(true)
        statusLabel.stringValue = problem.message
        statusLabel.textColor = .systemRed
        if !problem.keepsDigits {
            for index in fields.indices { setDigit("", at: index) }
        }
        alert.window.makeFirstResponder(problem.keepsDigits ? fields.last : fields.first)
    }

    private func finish() {
        NSApp.stopModal(withCode: .OK)
        // stopModal 只在处理完下一个事件后生效，补一个空事件让弹窗立刻收起
        NSApp.postEvent(.modalWakeUp, atStart: false)
    }

    private func setInputEnabled(_ enabled: Bool) {
        fields.forEach { $0.isEnabled = enabled }
        updateConfirmButton(enabled: enabled)
    }

    private func updateConfirmButton(enabled: Bool = true) {
        alert.buttons[0].isEnabled = enabled && values.allSatisfy { !$0.isEmpty }
    }

    private func setDigit(_ digit: String, at index: Int) {
        fields[index].stringValue = digit
        values[index] = digit
        updateConfirmButton()
    }

    // MARK: - 输入

    /// 只负责"往前打字"。删除由 doCommandBy 处理：那里能拿到"这次按键就是退格"的确切信号，
    /// 不用从"过滤后为空"去猜——误敲字母也会得到空文本，猜错就会把前面输好的数字连着清掉。
    func controlTextDidChange(_ notification: Notification) {
        guard let field = notification.object as? NSTextField,
              let index = fields.firstIndex(of: field) else { return }
        let digits = Self.digits(in: field.stringValue)
        // 从消息里整串粘贴：一次填满六格
        if digits.count == Self.length {
            for (position, digit) in digits.enumerated() { setDigit(String(digit), at: position) }
            alert.window.makeFirstResponder(fields.last)
            return
        }
        guard let digit = digits.last else {
            field.stringValue = values[index]
            return
        }
        setDigit(String(digit), at: index)
        if index + 1 < fields.count { alert.window.makeFirstResponder(fields[index + 1]) }
    }

    /// 本格有数字就先清空本格；已经空了就退到上一格并清空它，一次退格删一位。
    func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        guard commandSelector == #selector(NSResponder.deleteBackward(_:)),
              let field = control as? NSTextField,
              let index = fields.firstIndex(of: field) else { return false }
        if !field.stringValue.isEmpty {
            setDigit("", at: index)
        } else if index > 0 {
            setDigit("", at: index - 1)
            alert.window.makeFirstResponder(fields[index - 1])
        }
        return true
    }

    // MARK: - 界面

    private func makeAccessory(header: NSView?) -> NSView {
        let stack = NSStackView()
        stack.orientation = .vertical
        stack.spacing = 14
        stack.alignment = .centerX
        stack.translatesAutoresizingMaskIntoConstraints = false
        if let header { stack.addArrangedSubview(header) }

        let boxes = NSStackView(views: (0..<Self.length).map(makeDigitBox))
        boxes.spacing = 8
        stack.addArrangedSubview(boxes)

        // 固定留出两行：说明出现或消失时，弹窗里的东西不会上下跳
        statusLabel.font = .systemFont(ofSize: 12)
        statusLabel.alignment = .center
        statusLabel.translatesAutoresizingMaskIntoConstraints = false
        stack.addArrangedSubview(statusLabel)

        // NSAlert 按 accessoryView 的 frame 预留空间，外层必须是带明确 frame 的普通 NSView
        let accessory = NSView()
        accessory.addSubview(stack)
        NSLayoutConstraint.activate([
            statusLabel.widthAnchor.constraint(equalToConstant: 320),
            statusLabel.heightAnchor.constraint(equalToConstant: 32),
            stack.topAnchor.constraint(equalTo: accessory.topAnchor),
            stack.bottomAnchor.constraint(equalTo: accessory.bottomAnchor),
            stack.leadingAnchor.constraint(equalTo: accessory.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: accessory.trailingAnchor)
        ])
        accessory.frame = NSRect(origin: .zero, size: stack.fittingSize)
        return accessory
    }

    private func makeDigitBox(_ index: Int) -> NSView {
        let box = NSBox()
        box.boxType = .custom
        box.borderColor = .separatorColor
        box.cornerRadius = 6
        box.fillColor = .controlBackgroundColor

        let field = NSTextField()
        field.isBordered = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.alignment = .center
        field.font = .boldSystemFont(ofSize: 22)
        field.delegate = self
        field.setAccessibilityLabel(Localization.string(zh: "第 \(index + 1) 位", en: "Digit \(index + 1)"))
        fields.append(field)

        // 输入框四边撑满方框：整格都能点中，数字也稳定居中
        let content = box.contentView!
        field.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(field)
        NSLayoutConstraint.activate([
            box.widthAnchor.constraint(equalToConstant: 36),
            box.heightAnchor.constraint(equalToConstant: 44),
            field.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            field.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            field.topAnchor.constraint(equalTo: content.topAnchor),
            field.bottomAnchor.constraint(equalTo: content.bottomAnchor)
        ])
        return box
    }
}

extension NSEvent {
    static var modalWakeUp: NSEvent {
        NSEvent.otherEvent(
            with: .applicationDefined, location: .zero, modifierFlags: [], timestamp: 0,
            windowNumber: 0, context: nil, subtype: 0, data1: 0, data2: 0
        )!
    }
}
