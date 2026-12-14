import BenchKit
import SwiftUI
import UIKit

/// What the turn views read from SwiftUI's environment. Collection view
/// cells don't inherit it, so it's handed to each cell.
struct ChatEnvironment {
    var palette: CompanionPalette
    var showPicture: ((ShownPicture) -> Void)?
    var loadFullImage: (@Sendable (TranscriptImage) async -> TranscriptImage?)?
    var openStepFile: ((String) -> Void)?
    var agentStatuses: [String: AgentStatus] = [:]
}

/// A conversation, newest at the bottom: a collection view of the shared
/// turn views. Only what's on screen is built, heights are measured once
/// and kept, it stays at the bottom while you're there, holds still while
/// you read further up (with a count of what's new), and remembers where
/// you were.
struct ChatList: UIViewControllerRepresentable {
    let turns: [TranscriptTurn]
    let liveID: String?
    let environment: ChatEnvironment
    let hasMore: Bool
    let anchor: String?
    let footer: AnyView?
    let onTop: () -> Void
    let onAnchor: (String?) -> Void

    func makeUIViewController(context: Context) -> ChatListController {
        let controller = ChatListController()
        controller.onTop = onTop
        controller.onAnchor = onAnchor
        controller.restore = anchor
        return controller
    }

    func updateUIViewController(_ controller: ChatListController, context: Context) {
        controller.onTop = onTop
        controller.onAnchor = onAnchor
        controller.update(turns: turns, liveID: liveID, environment: environment, hasMore: hasMore, footer: footer)
    }
}

final class ChatListController: UIViewController, UICollectionViewDelegate {
    nonisolated private enum Item: Hashable, Sendable {
        case earlier
        case turn(String)
        case footer
    }

    var onTop: () -> Void = {}
    var onAnchor: (String?) -> Void = { _ in }
    /// The turn to open at, once.
    var restore: String?

    private var collectionView: UICollectionView!
    private var dataSource: UICollectionViewDiffableDataSource<Int, Item>!
    private var turns: [String: TranscriptTurn] = [:]
    private var order: [String] = []
    private var liveID: String?
    private var environment: ChatEnvironment?
    private var hasMore = false
    private var footer: AnyView?
    private var isAtBottom = true
    private var newCount = 0
    private var didFirstLayout = false
    private let newButton = UIButton(configuration: .filled())

    override func viewDidLoad() {
        super.viewDidLoad()
        var config = UICollectionLayoutListConfiguration(appearance: .plain)
        config.showsSeparators = false
        config.backgroundColor = .clear
        let layout = UICollectionViewCompositionalLayout { _, environment in
            let section = NSCollectionLayoutSection.list(using: config, layoutEnvironment: environment)
            section.interGroupSpacing = 14
            section.contentInsets = NSDirectionalEdgeInsets(top: 12, leading: 0, bottom: 16, trailing: 0)
            return section
        }
        collectionView = UICollectionView(frame: view.bounds, collectionViewLayout: layout)
        collectionView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        collectionView.backgroundColor = .clear
        collectionView.delegate = self
        collectionView.keyboardDismissMode = .interactive
        collectionView.alwaysBounceVertical = true
        collectionView.selfSizingInvalidation = .enabledIncludingConstraints
        view.addSubview(collectionView)

        let turnCell = UICollectionView.CellRegistration<UICollectionViewCell, String> { [weak self] cell, _, id in
            guard let self, let turn = turns[id], let environment else { return }
            cell.contentConfiguration = UIHostingConfiguration {
                TranscriptTurnView(turn: turn, isLive: id == self.liveID)
                    .environment(\.companionPalette, environment.palette)
                    .environment(\.showPicture, environment.showPicture)
                    .environment(\.loadFullImage, environment.loadFullImage)
                    .environment(\.openStepFile, environment.openStepFile)
                    .environment(\.agentStatuses, environment.agentStatuses)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .margins(.horizontal, 16)
            .margins(.vertical, 0)
            cell.backgroundConfiguration = .clear()
        }
        let earlierCell = UICollectionView.CellRegistration<UICollectionViewCell, Item> { [weak self] cell, _, _ in
            let palette = self?.environment?.palette ?? DK.standard
            cell.contentConfiguration = UIHostingConfiguration {
                HStack { Spacer(); ProgressView().tint(palette.inkMuted); Spacer() }.padding(.vertical, 8)
            }
            cell.backgroundConfiguration = .clear()
        }
        let footerCell = UICollectionView.CellRegistration<UICollectionViewCell, Item> { [weak self] cell, _, _ in
            let footer = self?.footer
            cell.contentConfiguration = UIHostingConfiguration { footer ?? AnyView(EmptyView()) }.margins(.horizontal, 16)
            cell.backgroundConfiguration = .clear()
        }
        dataSource = UICollectionViewDiffableDataSource(collectionView: collectionView) { collectionView, indexPath, item in
            switch item {
            case .turn(let id): collectionView.dequeueConfiguredReusableCell(using: turnCell, for: indexPath, item: id)
            case .earlier: collectionView.dequeueConfiguredReusableCell(using: earlierCell, for: indexPath, item: item)
            case .footer: collectionView.dequeueConfiguredReusableCell(using: footerCell, for: indexPath, item: item)
            }
        }

        newButton.isHidden = true
        newButton.configuration?.cornerStyle = .capsule
        newButton.configuration?.contentInsets = NSDirectionalEdgeInsets(top: 8, leading: 14, bottom: 8, trailing: 14)
        newButton.addAction(UIAction { [weak self] _ in self?.scrollToBottom(animated: true) }, for: .primaryActionTriggered)
        newButton.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(newButton)
        NSLayoutConstraint.activate([
            newButton.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            newButton.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor, constant: -12),
        ])
    }

    func update(turns new: [TranscriptTurn], liveID: String?, environment: ChatEnvironment, hasMore: Bool, footer: AnyView?) {
        let oldOrder = order
        let oldTurns = turns
        let liveChanged = liveID != self.liveID
        let oldLive = self.liveID
        self.environment = environment
        self.liveID = liveID
        self.hasMore = hasMore
        self.footer = footer
        turns = Dictionary(new.map { ($0.id, $0) }, uniquingKeysWith: { _, last in last })
        order = new.map(\.id)

        var snapshot = NSDiffableDataSourceSnapshot<Int, Item>()
        snapshot.appendSections([0])
        if hasMore, !order.isEmpty { snapshot.appendItems([.earlier]) }
        snapshot.appendItems(order.map { .turn($0) })
        if footer != nil { snapshot.appendItems([.footer]) }
        var changed = order.filter { id in oldTurns[id].map { $0 != turns[id] } ?? false }
        if liveChanged {
            for id in [oldLive, liveID].compactMap({ $0 }) where turns[id] != nil && !changed.contains(id) { changed.append(id) }
        }
        snapshot.reconfigureItems(changed.map { .turn($0) } + (footer != nil && oldOrder == order ? [.footer] : []))

        // Earlier messages arrived above: keep what's on screen still.
        let prepended = !oldOrder.isEmpty && order.count > oldOrder.count && order.last == oldOrder.last && order.first != oldOrder.first
        let appended = order.count > oldOrder.count && !prepended
        let wasAtBottom = isAtBottom
        let height = collectionView.contentSize.height
        let offset = collectionView.contentOffset.y

        dataSource.apply(snapshot, animatingDifferences: false) { [weak self] in
            guard let self else { return }
            if !didFirstLayout, !order.isEmpty {
                didFirstLayout = true
                if let restore, let index = order.firstIndex(of: restore), index < order.count - 2 {
                    collectionView.layoutIfNeeded()
                    collectionView.scrollToItem(at: indexPath(of: .turn(order[index]))!, at: .top, animated: false)
                    isAtBottom = false
                } else {
                    scrollToBottom(animated: false)
                }
                return
            }
            if prepended {
                collectionView.layoutIfNeeded()
                collectionView.contentOffset.y = offset + (collectionView.contentSize.height - height)
            } else if wasAtBottom {
                scrollToBottom(animated: appended && !UIAccessibility.isReduceMotionEnabled)
            } else if appended {
                newCount += order.count - oldOrder.count
                showNewButton()
            }
        }
    }

    private func indexPath(of item: Item) -> IndexPath? {
        dataSource.indexPath(for: item)
    }

    private func scrollToBottom(animated: Bool) {
        collectionView.layoutIfNeeded()
        let bottom = max(-collectionView.adjustedContentInset.top,
                         collectionView.contentSize.height - collectionView.bounds.height + collectionView.adjustedContentInset.bottom)
        collectionView.setContentOffset(CGPoint(x: 0, y: bottom), animated: animated)
        isAtBottom = true
        newCount = 0
        showNewButton()
    }

    private func showNewButton() {
        newButton.isHidden = newCount == 0 || isAtBottom
        if newCount > 0 {
            var title = AttributedString(newCount == 1 ? "1 new" : "\(newCount) new")
            title.font = .preferredFont(forTextStyle: .subheadline).withWeight(.semibold)
            newButton.configuration?.attributedTitle = title
            newButton.configuration?.image = UIImage(systemName: "arrow.down")
            newButton.configuration?.imagePadding = 6
            newButton.configuration?.baseBackgroundColor = environment.map { UIColor($0.palette.accent) }
            newButton.configuration?.baseForegroundColor = environment.map { UIColor($0.palette.onAccent) }
        }
    }

    func scrollViewDidScroll(_ scrollView: UIScrollView) {
        let distance = scrollView.contentSize.height - scrollView.bounds.height + scrollView.adjustedContentInset.bottom - scrollView.contentOffset.y
        isAtBottom = distance < 60
        if isAtBottom, newCount > 0 {
            newCount = 0
            showNewButton()
        }
        if scrollView.contentOffset.y < 400, hasMore, scrollView.isDragging || scrollView.isDecelerating {
            onTop()
        }
    }

    func scrollViewDidEndDecelerating(_ scrollView: UIScrollView) { saveAnchor() }
    func scrollViewDidEndDragging(_ scrollView: UIScrollView, willDecelerate decelerate: Bool) { if !decelerate { saveAnchor() } }

    /// Remembers the first turn on screen, or nothing when at the bottom.
    private func saveAnchor() {
        if isAtBottom { return onAnchor(nil) }
        let visible = collectionView.indexPathsForVisibleItems.sorted()
        for path in visible {
            if case .turn(let id) = dataSource.itemIdentifier(for: path) { return onAnchor(id) }
        }
    }
}

private extension UIFont {
    func withWeight(_ weight: UIFont.Weight) -> UIFont {
        UIFont.systemFont(ofSize: pointSize, weight: weight)
    }
}
