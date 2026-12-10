import AppKit

private final class BlurredRegionBox: NSObject {
    let region: AnnotationRenderer.BlurredRegion
    init(_ region: AnnotationRenderer.BlurredRegion) { self.region = region }
}

private final class OverlayCanvasView: NSView {
    weak var owner: CaptureOverlayView?
    override var isOpaque: Bool { false }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override func draw(_ dirtyRect: NSRect) {
        guard let context = NSGraphicsContext.current?.cgContext else { return }
        owner?.drawOverlay(in: context, dirtyRect: dirtyRect)
    }
}

@MainActor
final class CaptureOverlayView: NSView, NSTextViewDelegate {
    private static let noLayerActions: [String: CAAction] = [
        "bounds": NSNull(), "position": NSNull(), "frame": NSNull(), "hidden": NSNull(), "contentsRect": NSNull(), "opacity": NSNull()
    ]
    private static let dimOpacity: Float = 0.48
    private static let dimFillColor = NSColor.black.cgColor
    private static let promptAttributes: [NSAttributedString.Key: Any] = [
        .font: NSFont.systemFont(ofSize: 14, weight: .medium),
        .foregroundColor: NSColor.white
    ]
    private static let promptText = "Drag to capture · Esc to cancel" as NSString
    private static let promptTextSize = promptText.size(withAttributes: promptAttributes)

    private let snapshot: DisplaySnapshot
    private lazy var screenshot = NSImage(cgImage: snapshot.image, size: snapshot.logicalSize)
    private let blurredRegions = NSCache<NSNumber, BlurredRegionBox>()
    private let dimContainer: CALayer = {
        let layer = CALayer()
        layer.opacity = CaptureOverlayView.dimOpacity
        layer.allowsGroupOpacity = true
        layer.actions = CaptureOverlayView.noLayerActions
        return layer
    }()
    private let dimLayers: [CALayer] = (0..<4).map { _ in
        let layer = CALayer()
        layer.backgroundColor = CaptureOverlayView.dimFillColor
        layer.isOpaque = true
        layer.actions = CaptureOverlayView.noLayerActions
        return layer
    }
    private let overlayCanvas = OverlayCanvasView()
    private var dragOrigin: CGPoint?
    private(set) var selection: CGRect?
    private var tracking: NSTrackingArea?
    private var _toolbar: CaptureToolbar?
    private var uploadAvailability: (available: Bool, hint: String) = (false, "Sign in from the Snap menu to upload")
    var toolbar: CaptureToolbar {
        if let existing = _toolbar { return existing }
        let created = CaptureToolbar()
        created.isHidden = true
        created.onTool = { [weak self] tool in self?.changeTool(tool) }
        created.setTool(tool)
        created.setStyle(style)
        created.setUploadAvailability(uploadAvailability.available, hint: uploadAvailability.hint)
        created.setExporting(isExporting)
        created.updateHistory(canUndo: document.canUndo, canRedo: document.canRedo)
        created.onStyle = { [weak self] style in self?.changeStyle(style) }
        created.onUndo = { [weak self] in self?.undoAnnotation() }
        created.onRedo = { [weak self] in self?.redoAnnotation() }
        created.onCopy = { [weak self] in self?.onCopy?() }
        created.onUpload = { [weak self] in self?.onUpload?() }
        created.onSave = { [weak self] in self?.onSave?() }
        created.onCancel = { [weak self] in self?.onCancel?() }
        created.onStartOver = { [weak self] in self?.onStartOver?() }
        created.onPopOut = { [weak self] in self?.onPopOut?() }
        if !isInEditor { addSubview(created) }
        _toolbar = created
        return created
    }
    let document: AnnotationDocument
    private let settings: AnnotationSettings?
    private var tool: AnnotationTool = .rectangle
    private var toolBeforeSpace: AnnotationTool?
    private var style = AnnotationStyle()
    private var selectedID: UUID?
    private var draft: Annotation?
    private var moveOriginal: Annotation?
    private var annotationOrigin: CGPoint?
    private var textEditor: AnnotationTextEditor?
    private var editingText: Annotation?
    private var areaDrag: (start: CGPoint, selection: CGRect, toolbar: CGRect)?
    private var areaResize: (start: CGPoint, selection: CGRect, toolbar: CGRect, offset: CGPoint,
                             handle: SelectionGeometry.ResizeHandle)?
    private var annotationOffset: CGPoint = .zero
    private let borderHitWidth: CGFloat = 4
    private(set) var isInEditor = false
    private var contentOrigin: CGPoint {
        CGPoint(x: (selection?.minX ?? 0) + annotationOffset.x, y: (selection?.minY ?? 0) + annotationOffset.y)
    }
    var exportAnnotations: [Annotation] { document.annotations.map { $0.moved(by: annotationOffset) } }

    var onBeginSelection: (() -> Bool)?
    var onSelect: ((CGRect) -> Void)?
    var onMoveSelection: ((CGRect) -> Void)?
    var onResizeSelection: ((CGRect) -> Void)?
    var onCancel: (() -> Void)?
    var onCopy: (() -> Void)?
    var onUpload: (() -> Void)?
    var onSave: (() -> Void)?
    var onStartOver: (() -> Void)?
    var onPopOut: (() -> Void)?
    var isExporting = false {
        didSet {
            if isExporting { restoreTemporaryTool() }
            _toolbar?.setExporting(isExporting)
        }
    }

    init(snapshot: DisplaySnapshot, document: AnnotationDocument, settings: AnnotationSettings? = nil) {
        self.snapshot = snapshot
        self.document = document
        self.settings = settings
        let initial = settings?.beginCapture() ?? AnnotationDefaults()
        tool = initial.tool
        style = initial.style
        blurredRegions.countLimit = 6
        super.init(frame: CGRect(origin: .zero, size: snapshot.logicalSize))
        wantsLayer = true
        layerContentsRedrawPolicy = .onSetNeedsDisplay
        overlayCanvas.frame = bounds
        overlayCanvas.owner = self
        addSubview(overlayCanvas)
        dimContainer.frame = CGRect(origin: .zero, size: snapshot.logicalSize)
        for dim in dimLayers { dimContainer.addSublayer(dim) }
        updateBackdropLayer()
        updateDimLayers()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is unavailable") }
    override var acceptsFirstResponder: Bool { true }
    override var wantsUpdateLayer: Bool { true }

    override func updateLayer() {
        updateBackdropLayer()
    }

    private func updateBackdropLayer() {
        guard let layer else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.contents = snapshot.image
        layer.contentsGravity = .resize
        if isInEditor, let selection, snapshot.logicalSize.width > 0, snapshot.logicalSize.height > 0 {
            let w = snapshot.logicalSize.width
            let h = snapshot.logicalSize.height
            layer.contentsRect = CGRect(
                x: selection.minX / w,
                y: (h - selection.maxY) / h,
                width: selection.width / w,
                height: selection.height / h
            )
            layer.masksToBounds = true
        } else {
            layer.contentsRect = CGRect(x: 0, y: 0, width: 1, height: 1)
            layer.masksToBounds = false
        }
        dimContainer.contentsScale = layer.contentsScale
        if dimContainer.superlayer == nil {
            layer.insertSublayer(dimContainer, at: 0)
        }
        CATransaction.commit()
    }

    private func updateDimLayers() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if isInEditor {
            dimContainer.isHidden = true
        } else if let selection, selection.width > 0, selection.height > 0 {
            dimContainer.isHidden = false
            let w = snapshot.logicalSize.width
            let h = snapshot.logicalSize.height
            // Overlap four full-span opaque bands inside one group-opacity container so
            // subpixel selection edges never leave anti-aliasing seams across the dimmed area.
            let rects = [
                CGRect(x: 0, y: selection.maxY, width: w, height: max(0, h - selection.maxY)),
                CGRect(x: 0, y: 0, width: w, height: max(0, selection.minY)),
                CGRect(x: 0, y: 0, width: max(0, selection.minX), height: h),
                CGRect(x: selection.maxX, y: 0, width: max(0, w - selection.maxX), height: h)
            ]
            for (dim, rect) in zip(dimLayers, rects) {
                dim.isHidden = rect.width <= 0 || rect.height <= 0
                if !dim.isHidden { dim.frame = rect }
            }
        } else {
            dimContainer.isHidden = false
            dimLayers[0].frame = CGRect(origin: .zero, size: snapshot.logicalSize)
            dimLayers[0].isHidden = false
            for dim in dimLayers.dropFirst() { dim.isHidden = true }
        }
        CATransaction.commit()
    }

    func setUploadAvailability(_ available: Bool, hint: String) {
        uploadAvailability = (available, hint)
        _toolbar?.setUploadAvailability(available, hint: hint)
    }

    private func redrawOverlay(_ rect: CGRect? = nil) {
        if let rect {
            if !rect.isNull && !rect.isEmpty {
                overlayCanvas.setNeedsDisplay(rect)
            }
        } else {
            overlayCanvas.needsDisplay = true
        }
    }

    private func promptPillRect() -> CGRect {
        let size = Self.promptTextSize
        let frame = CGRect(x: (bounds.width - size.width) / 2, y: bounds.height - 76,
                           width: size.width, height: size.height)
        return frame.insetBy(dx: -16, dy: -10)
    }

    // Each display has its own window; the first drag must also select in a non-key overlay.
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect: bounds, options: [.activeAlways, .cursorUpdate, .mouseMoved, .mouseEnteredAndExited, .inVisibleRect], owner: self)
        addTrackingArea(area)
        tracking = area
    }

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: toolCursor)
        if let selection, dragOrigin == nil, !isExporting, !isInEditor {
            let cursor: NSCursor = areaDrag == nil ? .openHand : .closedHand
            let outer = selection.insetBy(dx: -borderHitWidth, dy: -borderHitWidth)
            let edges = [
                CGRect(x: outer.minX, y: outer.minY, width: outer.width, height: borderHitWidth * 2),
                CGRect(x: outer.minX, y: selection.maxY - borderHitWidth, width: outer.width, height: borderHitWidth * 2),
                CGRect(x: outer.minX, y: selection.minY, width: borderHitWidth * 2, height: selection.height),
                CGRect(x: selection.maxX - borderHitWidth, y: selection.minY, width: borderHitWidth * 2, height: selection.height)
            ]
            for edge in edges { addCursorRect(edge.intersection(bounds), cursor: cursor) }
            for handle in SelectionGeometry.ResizeHandle.allCases {
                addCursorRect(handle.hitRect(in: selection).intersection(bounds),
                              cursor: areaResize == nil ? .openHand : .closedHand)
            }
        }
        if let toolbar = _toolbar, !toolbar.isHidden, !isInEditor {
            addCursorRect(toolbar.frame, cursor: .arrow)
            addCursorRect(CGRect(x: toolbar.frame.minX, y: toolbar.frame.minY,
                                 width: 28, height: toolbar.frame.height), cursor: .openHand)
        }
    }

    override func cursorUpdate(with event: NSEvent) {
        if areaDrag != nil { NSCursor.closedHand.set(); return }
        if areaResize != nil { NSCursor.closedHand.set(); return }
        let point = convert(event.locationInWindow, from: nil)
        if !isInEditor, let toolbar = _toolbar, !toolbar.isHidden, toolbar.frame.contains(point) {
            if point.x < toolbar.frame.minX + 28 { NSCursor.openHand.set() }
            else { NSCursor.arrow.set() }
        }
        else {
            if resizeHandle(at: point) != nil { NSCursor.openHand.set() }
            else if isSelectionBorder(point) { NSCursor.openHand.set() }
            else { toolCursor.set() }
        }
    }

    private var toolCursor: NSCursor { tool == .select ? .arrow : .crosshair }

    private func resizeHandle(at point: CGPoint) -> SelectionGeometry.ResizeHandle? {
        guard !isInEditor, let selection, dragOrigin == nil, !isExporting else { return nil }
        return SelectionGeometry.ResizeHandle.allCases.first { $0.hitRect(in: selection).contains(point) }
    }

    private func isSelectionBorder(_ point: CGPoint) -> Bool {
        guard !isInEditor, let selection, dragOrigin == nil, !isExporting else { return false }
        if let toolbar = _toolbar, !toolbar.isHidden, toolbar.frame.contains(point) { return false }
        return (selection.insetBy(dx: -borderHitWidth, dy: -borderHitWidth).contains(point)
                && !selection.insetBy(dx: borderHitWidth, dy: borderHitWidth).contains(point))
    }

    override func mouseMoved(with event: NSEvent) { cursorUpdate(with: event) }
    override func mouseEntered(with event: NSEvent) { cursorUpdate(with: event) }

    // Direct offscreen draw fallback (on screen, updateLayer + dimLayers + overlayCanvas render via GPU).
    override func draw(_ dirtyRect: NSRect) {
        guard let context = NSGraphicsContext.current?.cgContext else { return }
        context.saveGState()
        defer { context.restoreGState() }
        if isInEditor {
            // A normal NSView can draw beyond its bounds. The editor must never
            // expose the frozen display outside the selected screenshot.
            context.clip(to: bounds)
            screenshot.draw(in: bounds, from: bounds, operation: .sourceOver, fraction: 1)
        } else {
            let drawRect = dirtyRect.intersection(CGRect(origin: .zero, size: snapshot.logicalSize))
            if !drawRect.isNull && !drawRect.isEmpty {
                screenshot.draw(in: drawRect, from: drawRect, operation: .copy, fraction: 1)
            }
            let mask = NSBezierPath(rect: bounds)
            if let selection, selection.width > 0, selection.height > 0 {
                mask.appendRect(selection)
            }
            mask.windingRule = .evenOdd
            NSColor.black.withAlphaComponent(0.48).setFill()
            mask.fill()
        }
        drawOverlay(in: context, dirtyRect: dirtyRect)
    }

    fileprivate func drawOverlay(in context: CGContext, dirtyRect: NSRect) {
        context.saveGState()
        defer { context.restoreGState() }
        if let selection, selection.width > 0, selection.height > 0 {
            let hasAnnotations = !document.annotations.isEmpty || draft != nil
            if hasAnnotations {
                context.saveGState()
                context.clip(to: selection)
                context.translateBy(x: contentOrigin.x, y: contentOrigin.y)
                var annotations = document.annotations.filter { $0.id != editingText?.id && $0.id != draft?.id }
                if let draft { annotations.append(draft) }
                let displayBounds = CGRect(origin: .zero, size: snapshot.logicalSize)
                let visibleSelection = selection.intersection(displayBounds)
                AnnotationRenderer.draw(
                    annotations,
                    in: CGRect(x: -annotationOffset.x, y: -annotationOffset.y,
                               width: selection.width, height: selection.height),
                    context: context,
                    blurredRegion: { [self] radius, displayRect in
                        let key = NSNumber(value: Double(radius))
                        let needed = displayRect.intersection(visibleSelection)
                        guard !needed.isNull, needed.width > 0, needed.height > 0 else { return nil }
                        if let cached = blurredRegions.object(forKey: key)?.region,
                           cached.logicalRect.contains(needed) {
                            return cached
                        }
                        let target = visibleSelection.isEmpty ? needed : visibleSelection
                        guard let region = try? AnnotationRenderer.blurredRegion(
                            snapshot.image, logicalSize: snapshot.logicalSize,
                            region: target, radius: radius) else { return nil }
                        blurredRegions.setObject(BlurredRegionBox(region), forKey: key)
                        return region
                    },
                    screenshotOrigin: CGPoint(x: -contentOrigin.x, y: -contentOrigin.y)
                )
                if let selected = annotations.first(where: { $0.id == selectedID }) {
                    context.setStrokeColor(NSColor.systemBlue.cgColor)
                    context.setLineWidth(1)
                    context.stroke(selected.bounds.insetBy(dx: -4, dy: -4))
                }
                context.restoreGState()
            }
            guard !isInEditor else { return }
            context.setStrokeColor(NSColor.white.withAlphaComponent(0.95).cgColor)
            context.setLineWidth(1)
            context.stroke(selection)
            if dragOrigin == nil {
                context.setStrokeColor(CGColor(gray: 0, alpha: 1))
                context.setLineWidth(2.5)
                let handleRect = selection.insetBy(dx: 1.5, dy: 1.5)
                context.beginPath()
                for handle in SelectionGeometry.ResizeHandle.allCases {
                    let anchor = handle.anchor(in: handleRect)
                    if (handle.movesLeft || handle.movesRight) && (handle.movesBottom || handle.movesTop) {
                        let dx: CGFloat = handle.movesLeft ? 11.5 : -11.5
                        let dy: CGFloat = handle.movesBottom ? 11.5 : -11.5
                        context.move(to: CGPoint(x: anchor.x + dx, y: anchor.y))
                        context.addLine(to: anchor)
                        context.addLine(to: CGPoint(x: anchor.x, y: anchor.y + dy))
                    } else {
                        let horizontal = handle.movesBottom || handle.movesTop
                        context.move(to: CGPoint(x: anchor.x - (horizontal ? 6 : 0),
                                                 y: anchor.y - (horizontal ? 0 : 6)))
                        context.addLine(to: CGPoint(x: anchor.x + (horizontal ? 6 : 0),
                                                    y: anchor.y + (horizontal ? 0 : 6)))
                    }
                }
                context.strokePath()
            }
        } else if !isInEditor {
            let size = Self.promptTextSize
            let frame = CGRect(x: (bounds.width - size.width) / 2, y: bounds.height - 76,
                               width: size.width, height: size.height)
            let pill = frame.insetBy(dx: -16, dy: -10)
            guard dirtyRect.intersects(pill) else { return }
            context.setFillColor(NSColor.black.withAlphaComponent(0.5).cgColor)
            context.addPath(CGPath(roundedRect: pill, cornerWidth: 10, cornerHeight: 10, transform: nil))
            context.fillPath()
            Self.promptText.draw(in: frame, withAttributes: Self.promptAttributes)
        }
    }

    override func mouseDown(with event: NSEvent) {
        guard !isExporting else { return }
        if let selection {
            commitText()
            let position = convert(event.locationInWindow, from: nil)
            let toolbarVisible = _toolbar?.isHidden == false
            let toolbarFrame = _toolbar?.frame ?? .zero
            if let handle = resizeHandle(at: position), !toolbarVisible || !toolbarFrame.contains(position) {
                cancelGesture(); selectedID = nil
                window?.makeKey(); window?.makeFirstResponder(self)
                areaResize = (position, selection, toolbarFrame, annotationOffset, handle)
                NSCursor.closedHand.set()
                redrawOverlay(selection.insetBy(dx: -16, dy: -16))
                return
            }
            if isSelectionBorder(position) {
                cancelGesture()
                window?.makeKey(); window?.makeFirstResponder(self)
                areaDrag = (position, selection, toolbarFrame)
                NSCursor.closedHand.set()
                redrawOverlay(selection.insetBy(dx: -16, dy: -16))
                return
            }
            guard selection.contains(position) else { return }
            window?.makeKey(); window?.makeFirstResponder(self)
            let point = CGPoint(x: position.x - contentOrigin.x, y: position.y - contentOrigin.y)
            selectedID = nil
            if tool == .select {
                if let annotation = document.hit(at: point) {
                    selectedID = annotation.id; style = annotation.style; _toolbar?.setStyle(style)
                    if event.clickCount == 2, annotation.tool == .text { beginText(annotation); return }
                    moveOriginal = annotation; draft = annotation; annotationOrigin = point
                }
            } else if tool == .numberStamp {
                draft = Annotation(tool: .numberStamp, points: [point], style: style,
                                   number: document.nextStampNumber)
                annotationOrigin = point
            } else if tool == .text {
                let rect = CGRect(x: point.x, y: max(-annotationOffset.y, point.y - style.fontSize * 1.4),
                                  width: min(280, selection.width - annotationOffset.x - point.x),
                                  height: min(point.y + annotationOffset.y, style.fontSize * 1.4))
                beginText(Annotation(tool: .text, points: [], style: style, textRect: rect))
            } else {
                draft = Annotation(tool: tool, points: [point, point], style: style)
                annotationOrigin = point
            }
            changed(); return
        }
        guard onBeginSelection?() == true else { return }
        window?.makeKey()
        window?.makeFirstResponder(self)
        dragOrigin = convert(event.locationInWindow, from: nil)
        selection = nil
        _toolbar?.isHidden = true
        updateDimLayers()
        redrawOverlay()
    }

    override func mouseDragged(with event: NSEvent) {
        if areaResize != nil { resizeSelection(with: event); return }
        if areaDrag != nil { moveSelection(with: event); return }
        if annotationOrigin != nil { updateAnnotation(event, isFinal: false); return }
        guard let dragOrigin, !isExporting else { return }
        let previous = selection
        let next = SelectionGeometry.rectangle(from: dragOrigin,
                                               to: convert(event.locationInWindow, from: nil), in: bounds)
        selection = next
        updateDimLayers()
        if let previous {
            redrawOverlay(previous.union(next).insetBy(dx: -4, dy: -4))
        } else {
            redrawOverlay(promptPillRect().union(next.insetBy(dx: -4, dy: -4)))
        }
    }

    override func mouseUp(with event: NSEvent) {
        if areaResize != nil {
            resizeSelection(with: event); areaResize = nil
            if let selection { onResizeSelection?(selection) }
            window?.invalidateCursorRects(for: self)
            cursorUpdate(with: event)
            redrawOverlay(selection?.insetBy(dx: -16, dy: -16))
            return
        }
        if areaDrag != nil {
            moveSelection(with: event)
            areaDrag = nil
            if let selection { onMoveSelection?(selection) }
            window?.invalidateCursorRects(for: self)
            cursorUpdate(with: event)
            redrawOverlay(selection?.insetBy(dx: -16, dy: -16))
            return
        }
        if annotationOrigin != nil {
            updateAnnotation(event, isFinal: true)
            if let draft { document.commit(draft) }
            cancelGesture(); changed(); return
        }
        guard let dragOrigin, !isExporting else { return }
        let previous = selection
        self.dragOrigin = nil
        let rectangle = SelectionGeometry.rectangle(from: dragOrigin,
                                                     to: convert(event.locationInWindow, from: nil), in: bounds)
        selection = rectangle.width > 0 && rectangle.height > 0 ? rectangle : nil
        updateDimLayers()
        if let selection {
            redrawOverlay((previous ?? selection).union(selection).insetBy(dx: -16, dy: -16))
            onSelect?(selection)
        } else {
            redrawOverlay()
        }
    }

    func showToolbar() {
        guard let selection else { return }
        var usableBounds = bounds
        if let screen = window?.screen {
            usableBounds = screen.visibleFrame.offsetBy(dx: -snapshot.frame.minX, dy: -snapshot.frame.minY)
        }
        let bar = toolbar
        bar.frame = SelectionGeometry.toolbarFrame(selection: selection,
                                                    size: CaptureToolbar.preferredSize, bounds: usableBounds)
        bar.movementBounds = usableBounds
        bar.isHidden = false
        window?.invalidateCursorRects(for: self)
    }

    // Keep display coordinates and annotation offsets intact while clipping to the crop.
    // Moving the actual view also preserves undo history and the current tool/style.
    func prepareForEditor() -> Bool {
        guard !isInEditor, !isExporting, let selection, prepareForExport() else { return false }
        restoreTemporaryTool()
        isInEditor = true
        let bar = toolbar
        bar.removeFromSuperview()
        bar.isInEditor = true
        removeFromSuperview()
        frame = CGRect(origin: .zero, size: selection.size)
        bounds = selection
        overlayCanvas.frame = selection
        overlayCanvas.bounds = selection
        clipsToBounds = true
        updateBackdropLayer()
        updateDimLayers()
        redrawOverlay()
        return true
    }

    func clearAnnotations() {
        guard !isExporting else { return }
        cancelText(); cancelGesture(); selectedID = nil
        document.reset()
        changed()
    }

    func clearSelection() {
        restoreTemporaryTool()
        areaResize = nil; annotationOffset = .zero
        areaDrag = nil
        cancelText(); cancelGesture(); selectedID = nil
        selection = nil
        dragOrigin = nil
        _toolbar?.isHidden = true
        updateDimLayers()
        redrawOverlay()
    }

    override func keyDown(with event: NSEvent) {
        if handleToolShortcut(event) { return }
        if event.keyCode == 53 {
            if let areaResize {
                selection = areaResize.selection; _toolbar?.frame = areaResize.toolbar; annotationOffset = areaResize.offset
                self.areaResize = nil
                updateDimLayers()
                window?.invalidateCursorRects(for: self); changed(); return
            }
            if let areaDrag {
                selection = areaDrag.selection; _toolbar?.frame = areaDrag.toolbar
                self.areaDrag = nil
                updateDimLayers()
                window?.invalidateCursorRects(for: self); changed(); return
            }
            if annotationOrigin != nil { cancelGesture(); changed(); return }
            if dragOrigin != nil { dragOrigin = nil; selection = nil; updateDimLayers(); changed(); return }
            if selectedID != nil { selectedID = nil; changed(); return }
            onCancel?(); return
        }
        if event.keyCode == 51 || event.keyCode == 117, let selectedID, !isExporting {
            document.delete(selectedID); self.selectedID = nil; changed(); return
        }
        super.keyDown(with: event)
    }

    override func keyUp(with event: NSEvent) {
        if handleToolShortcut(event) { return }
        super.keyUp(with: event)
    }

    // Called by the panel too, so toolbar focus does not swallow these shortcuts.
    func handleToolShortcut(_ event: NSEvent) -> Bool {
        if event.type == .keyUp, event.keyCode == 49, toolBeforeSpace != nil {
            restoreTemporaryTool()
            return true
        }
        guard event.type == .keyDown, selection != nil, dragOrigin == nil, !isExporting else { return false }
        let modifiers = event.modifierFlags.intersection([.command, .control, .option, .shift])
        guard modifiers.isEmpty || (event.keyCode == 48 && modifiers == .shift) else { return false }
        switch event.keyCode {
        case 49:
            guard textEditor == nil else { return false }
            if !event.isARepeat, toolBeforeSpace == nil {
                cancelGesture()
                toolBeforeSpace = tool
                updateTool(.select)
            }
            return true
        case 48:
            if !event.isARepeat {
                let tools = AnnotationTool.allCases
                let index = tools.firstIndex(of: toolBeforeSpace ?? tool)!
                let step = modifiers.contains(.shift) ? -1 : 1
                changeTool(tools[(index + step + tools.count) % tools.count])
            }
            return true
        default: return false
        }
    }

    func restoreTemporaryTool() {
        guard let previous = toolBeforeSpace else { return }
        toolBeforeSpace = nil
        updateTool(previous)
    }

    private func changeTool(_ newTool: AnnotationTool) {
        guard !isExporting else { return }
        settings?.record(tool: newTool)
        commitText(); cancelGesture(); selectedID = nil
        if toolBeforeSpace != nil {
            toolBeforeSpace = newTool
            updateTool(.select)
        } else {
            updateTool(newTool)
        }
    }

    private func updateTool(_ newTool: AnnotationTool) {
        tool = newTool
        _toolbar?.setTool(newTool)
        changed()
        window?.invalidateCursorRects(for: self)
        toolCursor.set()
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        // The text view keeps native text copy, selection, input-method and undo semantics.
        if textEditor != nil { return super.performKeyEquivalent(with: event) }
        let modifiers = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        guard modifiers == .command || modifiers == [.command, .shift] else {
            return super.performKeyEquivalent(with: event)
        }
        switch event.charactersIgnoringModifiers?.lowercased() {
        case "z": if modifiers.contains(.shift) { redoAnnotation() } else { undoAnnotation() }; return true
        case "c": onCopy?(); return true
        case "s": onSave?(); return true
        default: return super.performKeyEquivalent(with: event)
        }
    }

    func prepareForExport() -> Bool {
        guard annotationOrigin == nil, dragOrigin == nil, areaDrag == nil, areaResize == nil else { return false }
        commitText(); selectedID = nil; changed()
        return true
    }

    private func resizeSelection(with event: NSEvent) {
        guard let areaResize, !isExporting else { return }
        let previous = selection
        let point = convert(event.locationInWindow, from: nil)
        let original = areaResize.selection
        let rectangle = SelectionGeometry.resized(original, handle: areaResize.handle,
            delta: CGPoint(x: point.x - areaResize.start.x, y: point.y - areaResize.start.y), bounds: bounds)
        selection = rectangle
        annotationOffset = CGPoint(x: areaResize.offset.x + original.minX - rectangle.minX,
                                   y: areaResize.offset.y + original.minY - rectangle.minY)
        if let toolbar = _toolbar {
            toolbar.frame = SelectionGeometry.resizedToolbar(original: areaResize.toolbar, from: original,
                                                             to: rectangle, bounds: toolbar.movementBounds ?? bounds)
        }
        updateDimLayers()
        redrawOverlay((previous ?? rectangle).union(rectangle).insetBy(dx: -16, dy: -16))
    }

    private func moveSelection(with event: NSEvent) {
        guard let areaDrag, !isExporting else { return }
        let previous = selection
        let point = convert(event.locationInWindow, from: nil)
        let original = areaDrag.selection
        let origin = CGPoint(x: min(max(original.minX + point.x - areaDrag.start.x, bounds.minX), bounds.maxX - original.width),
                             y: min(max(original.minY + point.y - areaDrag.start.y, bounds.minY), bounds.maxY - original.height))
        let next = CGRect(origin: origin, size: original.size)
        selection = next
        if let toolbar = _toolbar {
            let limit = toolbar.movementBounds ?? bounds
            toolbar.frame.origin = CGPoint(
                x: min(max(areaDrag.toolbar.minX + origin.x - original.minX, limit.minX), max(limit.minX, limit.maxX - toolbar.frame.width)),
                y: min(max(areaDrag.toolbar.minY + origin.y - original.minY, limit.minY), max(limit.minY, limit.maxY - toolbar.frame.height)))
        }
        updateDimLayers()
        NSCursor.closedHand.set()
        redrawOverlay((previous ?? next).union(next).insetBy(dx: -16, dy: -16))
    }

    private func updateAnnotation(_ event: NSEvent, isFinal: Bool) {
        guard !isExporting, let selection, let origin = annotationOrigin else { return }
        let previousBounds = draft?.bounds
        let position = convert(event.locationInWindow, from: nil)
        var point = CGPoint(x: position.x - contentOrigin.x, y: position.y - contentOrigin.y)
        if let original = moveOriginal {
            draft = original.moved(by: CGPoint(x: point.x - origin.x, y: point.y - origin.y))
        } else if var annotation = draft {
            if annotation.tool == .numberStamp { return }
            point = SelectionGeometry.clamped(point, to: CGRect(x: -annotationOffset.x, y: -annotationOffset.y,
                                                               width: selection.width, height: selection.height))
            if annotation.tool == .pen {
                if let last = annotation.points.last {
                    let dx = point.x - last.x, dy = point.y - last.y
                    if (isFinal && last != point) || (dx * dx + dy * dy >= 2.25) {
                        annotation.points.append(point)
                    }
                } else {
                    annotation.points.append(point)
                }
            } else { annotation.points = [origin, point] }
            draft = annotation
        }
        if let draft {
            let margin = max(20, draft.style.width * 4)
            let dirty = (previousBounds ?? draft.bounds).union(draft.bounds).insetBy(dx: -margin, dy: -margin)
                .offsetBy(dx: contentOrigin.x, dy: contentOrigin.y)
            redrawOverlay(dirty.intersection(selection.insetBy(dx: -1, dy: -1)))
        }
    }

    private func cancelGesture() { draft = nil; moveOriginal = nil; annotationOrigin = nil }
    private func changed() {
        _toolbar?.updateHistory(canUndo: document.canUndo, canRedo: document.canRedo)
        _toolbar?.setContextualTool(document.annotations.first(where: { $0.id == selectedID })?.tool ?? tool)
        redrawOverlay(selection?.insetBy(dx: -16, dy: -16))
    }
    private func changeStyle(_ newStyle: AnnotationStyle) {
        guard !isExporting else { return }
        commitText(); cancelGesture(); style = newStyle
        settings?.record(style: newStyle)
        if var selected = document.annotations.first(where: { $0.id == selectedID }) {
            selected.style = newStyle
            if selected.tool == .text {
                let top = selected.textRect.maxY
                let height = min(top + annotationOffset.y, AnnotationRenderer.textHeight(selected.text, width: selected.textRect.width, style: newStyle))
                selected.textRect.origin.y = top - height
                selected.textRect.size.height = height
            }
            document.commit(selected)
        }
        changed()
    }
    private func undoAnnotation() {
        guard !isExporting else { return }
        commitText(); cancelGesture(); selectedID = nil; document.undo(); changed()
    }
    private func redoAnnotation() {
        guard !isExporting else { return }
        commitText(); cancelGesture(); selectedID = nil; document.redo(); changed()
    }

    private func beginText(_ annotation: Annotation) {
        guard let selection, annotation.textRect.width > 0, annotation.textRect.height > 0 else { return }
        restoreTemporaryTool()
        editingText = annotation
        let editor = AnnotationTextEditor(frame: annotation.textRect.offsetBy(dx: contentOrigin.x, dy: contentOrigin.y))
        editor.isRichText = false; editor.drawsBackground = false; editor.allowsUndo = true
        editor.textContainerInset = .zero; editor.textContainer?.lineFragmentPadding = 0
        editor.textContainer?.widthTracksTextView = true
        editor.isHorizontallyResizable = false; editor.isVerticallyResizable = false
        editor.typingAttributes = AnnotationRenderer.attributes(for: annotation.style)
        editor.textStorage?.setAttributedString(NSAttributedString(string: annotation.text, attributes: editor.typingAttributes))
        editor.insertionPointColor = annotation.style.color.nsColor
        editor.delegate = self
        editor.onCommit = { [weak self] in self?.commitText() }
        editor.onCancel = { [weak self] in self?.cancelText() }
        textEditor = editor
        if let toolbar = _toolbar, toolbar.superview === self {
            addSubview(editor, positioned: .below, relativeTo: toolbar)
        } else {
            addSubview(editor)
        }
        window?.makeFirstResponder(editor)
        resizeTextEditor()
        redrawOverlay(selection.insetBy(dx: -16, dy: -16))
    }

    func textDidChange(_ notification: Notification) { resizeTextEditor() }

    private func resizeTextEditor() {
        guard let editor = textEditor, let annotation = editingText, let selection,
              let layout = editor.layoutManager, let container = editor.textContainer else { return }
        container.containerSize = CGSize(width: annotation.textRect.width, height: 10000)
        layout.ensureLayout(for: container)
        let height = min(annotation.textRect.maxY + annotationOffset.y, max(annotation.style.fontSize * 1.4, layout.usedRect(for: container).height))
        editor.frame = CGRect(x: annotation.textRect.minX + contentOrigin.x,
                              y: annotation.textRect.maxY + contentOrigin.y - height,
                              width: annotation.textRect.width, height: height)
    }

    private func commitText() {
        guard let editor = textEditor, var annotation = editingText, let selection else { return }
        annotation.text = editor.string
        annotation.textRect = editor.frame.offsetBy(dx: -contentOrigin.x, dy: -contentOrigin.y)
        document.commit(annotation)
        closeTextEditor(); changed()
    }
    private func cancelText() { closeTextEditor(); changed() }
    private func closeTextEditor() {
        textEditor?.delegate = nil; textEditor?.removeFromSuperview()
        textEditor = nil; editingText = nil
        window?.makeFirstResponder(self)
    }
}
