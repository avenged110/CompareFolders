// MARK: - RowNode.swift
// Copyright © 2026 avenged110.
// SPDX-License-Identifier: GPL-3.0-only
// Wraps the engine's flat rows into the reference-typed tree that
// `NSOutlineView` addresses by object identity. The full hierarchy is built
// once; changing a filter only recomputes which children are visible rather
// than reallocating every node.

import Foundation

/// One node of the results, as the outline view sees them.
///
/// `NSOutlineView` addresses its content by object identity, so the flat rows
/// the engine produces are wrapped in reference types once, when a comparison
/// finishes. The full hierarchy in `children` is built that one time and never
/// rebuilt; filtering only recomputes `visibleChildren`, so changing a filter
/// or typing in the search field costs a traversal rather than allocating a
/// hundred thousand objects again.
@MainActor
final class RowNode {
    /// Every row of the results: the one array, shared with them and by all
    /// the nodes. A node holding its own copy of its row would come to more
    /// than everything else a finished comparison keeps.
    private let rows: [ComparisonRow]
    /// The row's position in `rows`, which is also its `ComparisonRow.id`.
    let id: Int32
    /// What differs about the row under the current filter: any difference the
    /// user has asked to be treated as identical is already cleared.
    ///
    /// Recomputed by `prune`, which visits every node whenever the filter
    /// changes anyway.
    fileprivate(set) var effectiveFlags: ComparisonFlags
    /// Every child, regardless of the current filter.
    var children: [RowNode] = []
    /// The children the current filter admits.
    var visibleChildren: [RowNode] = []

    private init(_ index: Int, of rows: [ComparisonRow]) {
        self.rows = rows
        id = Int32(index)
        effectiveFlags = rows[index].flags
    }

    var row: ComparisonRow { rows[Int(id)] }

    /// The row as the current filter has it, which is the one to draw.
    var effectiveRow: ComparisonRow {
        var row = row
        row.flags = effectiveFlags
        return row
    }

    var isExpandable: Bool { !visibleChildren.isEmpty }

    /// Builds the full hierarchy from the engine's flat, parent-before-child rows.
    static func buildTree(from rows: [ComparisonRow]) -> [RowNode] {
        let nodes = rows.indices.map { RowNode($0, of: rows) }
        // Counted first, so that no folder's list is left with room to spare.
        var childCounts = [Int32](repeating: 0, count: rows.count)
        for row in rows where row.parent >= 0 { childCounts[Int(row.parent)] += 1 }
        for (node, count) in zip(nodes, childCounts) where count > 0 {
            node.children.reserveCapacity(Int(count))
        }
        var roots: [RowNode] = []
        for (node, row) in zip(nodes, rows) {
            let parent = row.parent
            // The walk always emits a folder before anything inside it, so a
            // parent's node is guaranteed to exist by the time a child needs it.
            if parent >= 0 {
                nodes[Int(parent)].children.append(node)
            } else {
                roots.append(node)
            }
        }
        return roots
    }
}

extension ComparisonFilter {
    /// Recomputes `visibleChildren` throughout the tree and returns the roots
    /// that survive.
    ///
    /// A folder that the filter itself would reject is still kept when
    /// something inside it survives. Without that, hiding identical items
    /// would hide an unchanged folder and take every differing file inside it
    /// off screen — the exact opposite of what the filter is for.
    @MainActor
    func apply(to roots: [RowNode]) -> [RowNode] {
        let search = PathSearch(searchText)
        return roots.filter { prune($0, search) }
    }

    /// Returns whether `node` survives.
    @MainActor
    private func prune(_ node: RowNode, _ search: PathSearch) -> Bool {
        let visible = node.children.filter { prune($0, search) }
        // The same list when nothing was taken out of it, not a second one.
        node.visibleChildren = visible.count == node.children.count ? node.children : visible
        let row = effective(node.row)
        node.effectiveFlags = row.flags
        return !visible.isEmpty || accepts(row, matching: search)
    }
}
