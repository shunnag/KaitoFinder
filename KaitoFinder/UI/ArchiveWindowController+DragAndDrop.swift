import AppKit

/// 一覧の項目のドラッグと、一覧へのドロップ（NSOutlineViewDataSource）。
extension ArchiveWindowController {
    // MARK: - ドラッグ元

    func outlineView(_ outlineView: NSOutlineView, pasteboardWriterForItem item: Any) -> (any NSPasteboardWriting)? {
        guard let node = item as? EntryNode, let session = archiveSession, !operationInFlight else { return nil }
        // provider ごとに全選択を走査すると、大量選択で二乗になる。祖先だけを調べる。
        if outlineView.isRowSelected(outlineView.row(forItem: node)) {
            var ancestor = node.parent
            while let parent = ancestor {
                if outlineView.isRowSelected(outlineView.row(forItem: parent)) { return nil }
                ancestor = parent.parent
            }
        }
        do {
            let promise = try FilePromiseRegistry.shared.register(
                payload: ArchiveEntryPayload(node: node, session: session, generation: generation), session: session, owner: promiseOwner)
            return promise.provider
        } catch {
            NSLog("ドラッグ項目を作成できません: %@", String(describing: error))
            return nil
        }
    }

    func outlineView(_ outlineView: NSOutlineView, draggingSession session: NSDraggingSession,
                     willBeginAt screenPoint: NSPoint, forItems draggedItems: [Any]) {
        self.outlineView.cancelPendingClickRename()
        draggedNodes = selectionRoots(draggedItems as? [EntryNode] ?? [])
        FilePromiseRegistry.shared.beganPending(sessionID: session.draggingSequenceNumber, owner: promiseOwner)
        configureDragImages(session)
    }

    /// 既定のドラッグ画像は各行のセルビューから作られ、画面外の行ではセルが配置されないまま描かれて崩れる。
    /// pasteboard の項目（writer を返した行と同じ順序 = draggedNodes）ごとにアイコンと名前だけで組み立て直し、
    /// 複数項目は Finder と同じく重ねて表示する。サムネイルは生成済みのものだけを使う。
    private func configureDragImages(_ session: NSDraggingSession) {
        let nodes = draggedNodes
        guard !nodes.isEmpty else { return }
        if nodes.count > 1 { session.draggingFormation = .stack }
        var index = 0
        session.enumerateDraggingItems(options: [], for: outlineView, classes: [NSPasteboardItem.self], searchOptions: [:]) { item, _, _ in
            defer { index += 1 }
            guard index < nodes.count else { return }
            let node = nodes[index]
            let image = self.thumbnailProvider?.cachedThumbnail(for: node) ?? self.icon(for: node)
            let name = node.name
            var frame = item.draggingFrame
            let height = frame.height > 0 ? frame.height : self.outlineView.rowHeight
            let font = NSFont.systemFont(ofSize: CGFloat(self.listTextSize))
            let iconSize = self.listIconSize.pointSize
            frame.size = NSSize(width: ArchiveDragImage.layout(name: name, height: height, font: font, iconSize: iconSize).width,
                                height: height)
            item.draggingFrame = frame
            item.imageComponentsProvider = { ArchiveDragImage.components(icon: image, name: name, height: height, font: font, iconSize: iconSize) }
        }
    }

    func outlineView(_ outlineView: NSOutlineView, draggingSession session: NSDraggingSession,
                     endedAt screenPoint: NSPoint, operation: NSDragOperation) {
        draggedNodes = []
        FilePromiseRegistry.shared.ended(sessionID: session.draggingSequenceNumber)
    }

    // MARK: - ドロップ先

    private func dropFolder(_ item: Any?) -> String {
        ArchiveDropTarget.folder(for: (item as? EntryNode).map(ArchiveDropTarget.Row.init), blankArea: displayedFolder)
    }

    var canReceiveTabDrag: Bool { archiveSession != nil && !isLocked && !operationInFlight }

    // AppKit に返す操作とハイライト先を一緒に決める。別ウインドウは従来の promise copy。
    private func dropDecision(isLocal: Bool, draggedNodes: [EntryNode], hovered: EntryNode?, mask: NSDragOperation,
                              hasFiles: Bool) -> (operation: NSDragOperation, folder: EntryNode?) {
        guard let session = archiveSession else { return ([], nil) }
        if isLocal {
            switch ArchiveDropTarget.localOperation(dragged: draggedNodes.map(ArchiveDropTarget.Row.init),
                target: ArchiveDropTarget.folder(for: hovered.map(ArchiveDropTarget.Row.init), blankArea: displayedFolder), mask: mask,
                capabilities: session.capabilities, busy: operationInFlight) {
            case .move: return (.move, ArchiveDropTarget.node(for: hovered, in: root))
            case .copy:
                guard canReadEntries else { return ([], nil) }
            case .none: return ([], nil)
            }
        }
        guard ArchiveDropTarget.accepts(capabilities: session.capabilities, offersCopy: mask.contains(.copy),
                                        hasFiles: hasFiles, busy: operationInFlight) else { return ([], nil) }
        return (.copy, session.capabilities.canEdit ? ArchiveDropTarget.node(for: hovered, in: root) : nil)
    }

    func outlineView(_ outlineView: NSOutlineView, validateDrop info: any NSDraggingInfo,
                     proposedItem item: Any?, proposedChildIndex index: Int) -> NSDragOperation {
        let row = outlineView.row(at: outlineView.convert(info.draggingLocation, from: nil))
        let hovered = row >= 0 ? outlineView.item(atRow: row) as? EntryNode : nil
        let decision = dropDecision(isLocal: (info.draggingSource as AnyObject?) === outlineView,
            draggedNodes: draggedNodes, hovered: hovered, mask: info.draggingSourceOperationMask,
            hasFiles: ArchiveIncomingPasteboard.representation(AppKitArchivePasteboard(pasteboard: info.draggingPasteboard)) != .none)
        guard !decision.operation.isEmpty else { return [] }
        outlineView.setDropItem(decision.folder, dropChildIndex: NSOutlineViewDropOnItemIndex)
        return decision.operation
    }

    func outlineView(_ outlineView: NSOutlineView, acceptDrop info: any NSDraggingInfo,
                     item: Any?, childIndex index: Int) -> Bool {
        guard let session = archiveSession, !operationInFlight else { return false }
        if (info.draggingSource as AnyObject?) === outlineView {
            let folder = dropFolder(item)
            switch ArchiveDropTarget.localOperation(dragged: draggedNodes.map(ArchiveDropTarget.Row.init),
                target: folder, mask: info.draggingSourceOperationMask, capabilities: session.capabilities, busy: operationInFlight) {
            case .move: return startMove(nodes: draggedNodes, to: folder)
            case .copy:
                guard canReadEntries else { return false }
            case .none: return false
            }
        }
        guard info.draggingSourceOperationMask.contains(.copy) else { return false }
        let pasteboard = info.draggingPasteboard
        do {
            switch ArchiveIncomingPasteboard.readDrop(AppKitArchivePasteboard(pasteboard: pasteboard)) {
            case .promises(let receivers):
                guard !receivers.isEmpty else { return false }
                let source = (info.draggingSource as? NSView)?.window?.windowController as? ArchiveWindowController
                let paths = source.map { $0.draggedNodes.map(\.path) }
                let incoming = try ArchiveIncomingFiles(receivers: receivers, originalPaths: paths)
                let sourceDocument = source?.document as? ArchiveDocument
                startImport(urls: [], incoming: incoming, folder: dropFolder(item), incomingLocation: sourceDocument?.fileURL?.lastPathComponent)
            case .fileURLs(let urls):
                guard !urls.isEmpty else { return false }
                startImport(urls: urls, incoming: nil, folder: dropFolder(item))
            case .none: return false
            }
            return true
        } catch { reportFailure(ArchiveErrorText.describe(error, bundle: bundle), .importing()); return false }
    }
}
