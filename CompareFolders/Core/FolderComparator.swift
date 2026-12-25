// MARK: - FolderComparator.swift
// Copyright © 2026 avenged110.
// SPDX-License-Identifier: GPL-3.0-only
// Lines two scanned trees up against each other with a single ordered merge
// walk, emitting one row per item and queuing matched file pairs for the
// parallel byte-for-byte content checks that run afterwards.

import Foundation

/// Lines two scanned trees up against each other.
enum FolderComparator {

    /// Walks both trees in parallel and produces one row per item.
    ///
    /// Both trees are sorted by `FilenameOrder`, so a single ordered merge is
    /// enough to pair items up — no lookups, no hashing, one pass.
    ///
    /// - Returns: The rows, and the positions among them of the matched files
    ///   whose bytes are still to be compared. Those reads happen afterwards
    ///   and in parallel, so that one slow file cannot stall the walk.
    static func compare(
        left: DirectoryTree,
        right: DirectoryTree,
        options: ComparisonOptions,
        cancellation: CancellationFlag
    ) -> (rows: [ComparisonRow], pending: [Int32]) {
        var rows: [ComparisonRow] = []
        var pending: [Int32] = []
        let wantsContent = options.contains(.fileContent)

        /// Appends a row and returns its position, which is also its `id`.
        ///
        /// Depth and hiddenness are taken from the parent's row, already
        /// emitted, rather than searched for in the path: on a large tree
        /// those searches cost more than the rest of the walk put together.
        func emit(
            name: String,
            flags: ComparisonFlags,
            kind: FileKind,
            leftPath: String?,
            rightPath: String?,
            leftAttributes: FileAttributes?,
            rightAttributes: FileAttributes?,
            parent: Int32
        ) -> Int {
            let index = rows.count
            let enclosing = parent >= 0 ? rows[Int(parent)] : nil
            rows.append(ComparisonRow(
                id: Int32(index),
                flags: flags,
                kind: kind,
                leftPath: leftPath,
                rightPath: rightPath,
                leftAttributes: leftAttributes,
                rightAttributes: rightAttributes,
                parent: parent,
                depth: enclosing.map { $0.depth + 1 } ?? 0,
                isHidden: enclosing?.isHidden == true
                    || name.utf8.first == UInt8(ascii: ".")))
            return index
        }

        /// Reports an item that exists on one side only.
        ///
        /// A whole folder that is present on just one side is reported as a
        /// single row rather than being expanded: the fact that it is absent
        /// is the finding, and listing its ten thousand descendants as ten
        /// thousand more findings would bury it.
        ///
        /// Unless the other side's folder could not be listed in full: the item
        /// may well be there, and calling it missing would be a guess. The
        /// folder's own row says that it could not be read.
        func emitOneSided(
            _ tree: DirectoryTree, _ index: Int32, prefix: String,
            isLeft: Bool, isOtherIncomplete: Bool, parent: Int32
        ) {
            guard !isOtherIncomplete else { return }
            let node = tree[index]
            let path = Self.path(prefix, node.name)
            _ = emit(
                name: node.name,
                flags: isLeft ? .removed : .added,
                kind: node.kind,
                leftPath: isLeft ? path : nil,
                rightPath: isLeft ? nil : path,
                leftAttributes: isLeft ? node.knownAttributes : nil,
                rightAttributes: isLeft ? nil : node.knownAttributes,
                parent: parent)
        }

        /// One matched pair of directories whose children are being merged,
        /// and how far through each side's children the merge has got.
        struct Level {
            let leftChildren: ArraySlice<Int32>
            let rightChildren: ArraySlice<Int32>
            var l: Int
            var r: Int
            let leftPrefix: String
            let rightPrefix: String
            /// Whether the two prefixes are spelled alike to the byte.
            let samePrefix: Bool
            let isLeftIncomplete: Bool
            let isRightIncomplete: Bool
            let parent: Int32
        }

        /// The folders currently being merged, innermost last.
        ///
        /// A work list rather than recursion, for the reason the scanner gives:
        /// a hierarchy a few hundred levels deep — which the file system allows
        /// — would otherwise overflow the stack of the thread this runs on.
        /// Descending pushes a level and finishing one pops back to its parent
        /// exactly where it left off, so rows come out in the same order a
        /// recursive walk would produce.
        var levels: [Level] = []

        func descend(
            leftIndex: Int32, rightIndex: Int32,
            leftPrefix: String, rightPrefix: String, samePrefix: Bool, parent: Int32
        ) {
            let leftChildren = left.children(of: leftIndex)
            let rightChildren = right.children(of: rightIndex)
            levels.append(Level(
                leftChildren: leftChildren, rightChildren: rightChildren,
                l: leftChildren.startIndex, r: rightChildren.startIndex,
                leftPrefix: leftPrefix, rightPrefix: rightPrefix,
                samePrefix: samePrefix,
                isLeftIncomplete: left[leftIndex].gap == .contents,
                isRightIncomplete: right[rightIndex].gap == .contents, parent: parent))
        }

        /// Advances the innermost level by one item, or pops it when it is done.
        func step() {
            let top = levels.count - 1
            let level = levels[top]
            let l = level.l, r = level.r
            let leftDone = l >= level.leftChildren.endIndex
            let rightDone = r >= level.rightChildren.endIndex

            if leftDone && rightDone {
                levels.removeLast()
                return
            }
            if rightDone {
                levels[top].l += 1
                emitOneSided(left, level.leftChildren[l], prefix: level.leftPrefix,
                             isLeft: true, isOtherIncomplete: level.isRightIncomplete,
                             parent: level.parent)
                return
            }
            if leftDone {
                levels[top].r += 1
                emitOneSided(right, level.rightChildren[r], prefix: level.rightPrefix,
                             isLeft: false, isOtherIncomplete: level.isLeftIncomplete,
                             parent: level.parent)
                return
            }

            let leftChild = level.leftChildren[l]
            let rightChild = level.rightChildren[r]
            let leftName = left[leftChild].name
            let rightName = right[rightChild].name
            var order = FilenameOrder.matchingCompare(leftName, rightName)
            if order == .orderedSame && leftName != rightName {
                // The same item but for case. A case-sensitive volume can hold
                // both spellings at once, so an exact counterpart further along
                // has first claim: pairing `File` with `file` while a real
                // `file` waits behind it would report that one as missing.
                if spelling(rightName, isAheadOf: l, in: level.leftChildren, left) {
                    order = .orderedAscending
                } else if spelling(leftName, isAheadOf: r, in: level.rightChildren, right) {
                    order = .orderedDescending
                }
            }
            switch order {
            case .orderedSame:
                // Advanced before pairing: a matched folder pushes its own
                // level, and this one must resume past it afterwards.
                levels[top].l += 1
                levels[top].r += 1
                pair(leftChild, rightChild, in: level)
            case .orderedAscending:
                levels[top].l += 1
                emitOneSided(left, leftChild, prefix: level.leftPrefix,
                             isLeft: true, isOtherIncomplete: level.isRightIncomplete,
                             parent: level.parent)
            case .orderedDescending:
                levels[top].r += 1
                emitOneSided(right, rightChild, prefix: level.rightPrefix,
                             isLeft: false, isOtherIncomplete: level.isLeftIncomplete,
                             parent: level.parent)
            }
        }

        /// Whether `name`, spelled exactly so, follows `position` among
        /// `children`. Every spelling of one item sorts together, so the search
        /// ends at the first name that is a different item.
        func spelling(
            _ name: String, isAheadOf position: Int,
            in children: ArraySlice<Int32>, _ tree: DirectoryTree
        ) -> Bool {
            for index in children[(position + 1)...] {
                let other = tree[index].name
                if other == name { return true }
                if FilenameOrder.matchingCompare(other, name) != .orderedSame { return false }
            }
            return false
        }

        /// Handles two items that matched by name.
        func pair(_ leftIndex: Int32, _ rightIndex: Int32, in level: Level) {
            let leftNode = left[leftIndex]
            let rightNode = right[rightIndex]
            let parent = level.parent
            // Nearly every item has one path on both sides, and then the row
            // holds one string twice over rather than two equal ones: paths are
            // most of what a finished comparison keeps in memory. Compared as
            // bytes, because `==` calls two spellings of an accent equal and
            // each side has to keep its own.
            let leftPath = Self.path(level.leftPrefix, leftNode.name)
            let samePath = level.samePrefix
                && leftNode.name.utf8.elementsEqual(rightNode.name.utf8)
            let rightPath = samePath
                ? leftPath : Self.path(level.rightPrefix, rightNode.name)

            guard let leftAttributes = leftNode.knownAttributes,
                  let rightAttributes = rightNode.knownAttributes else {
                // Both are there, and there is nothing to compare one of them by.
                _ = emit(
                    name: leftNode.name,
                    flags: .unreadable,
                    kind: (leftNode.knownAttributes ?? rightNode.attributes).kind,
                    leftPath: leftPath, rightPath: rightPath,
                    leftAttributes: leftNode.knownAttributes,
                    rightAttributes: rightNode.knownAttributes,
                    parent: parent)
                return
            }

            guard leftNode.kind == rightNode.kind else {
                // Same name, different sort of object entirely.
                _ = emit(
                    name: leftNode.name,
                    flags: .replaced, kind: leftNode.kind,
                    leftPath: leftPath, rightPath: rightPath,
                    leftAttributes: leftAttributes,
                    rightAttributes: rightAttributes,
                    parent: parent)
                return
            }

            var flags = attributeFlags(leftAttributes, rightAttributes)
            if leftNode.gap != .none || rightNode.gap != .none { flags.insert(.unreadable) }
            let rowIndex = emit(
                name: leftNode.name,
                flags: flags, kind: leftNode.kind,
                leftPath: leftPath, rightPath: rightPath,
                leftAttributes: leftAttributes,
                rightAttributes: rightAttributes,
                parent: parent)

            if leftNode.kind.isDirectory {
                descend(
                    leftIndex: leftIndex, rightIndex: rightIndex,
                    leftPrefix: leftPath, rightPrefix: rightPath, samePrefix: samePath,
                    parent: Int32(rowIndex))
            } else if wantsContent {
                pending.append(Int32(rowIndex))
            }
        }

        // The two roots themselves are not compared — the user chose them, and
        // reporting that two folders picked by hand have different names or
        // permissions is noise, not a finding.
        descend(
            leftIndex: DirectoryTree.rootIndex, rightIndex: DirectoryTree.rootIndex,
            leftPrefix: "", rightPrefix: "", samePrefix: true, parent: -1)
        while !levels.isEmpty {
            if cancellation.isCanceled { break }
            step()
        }

        return (rows, pending)
    }

    /// `name` inside the folder at `prefix`, in a string with no room to spare.
    ///
    /// Joining with `+` grows the string as it goes and keeps the slack, which
    /// over a hundred thousand paths is megabytes of nothing.
    private static func path(_ prefix: String, _ name: String) -> String {
        guard !prefix.isEmpty else { return name }
        var path = ""
        path.reserveCapacity(prefix.utf8.count + 1 + name.utf8.count)
        path += prefix
        path += "/"
        path += name
        return path
    }

    // MARK: - Attributes

    /// Every attribute difference between two items of the same kind.
    ///
    /// Sizes are deliberately only compared for non-directories: a directory's
    /// reported size describes how the volume stores its index, not what is in
    /// it, and would differ constantly for no useful reason.
    static func attributeFlags(
        _ left: FileAttributes, _ right: FileAttributes
    ) -> ComparisonFlags {
        var flags: ComparisonFlags = []
        if left.permissions != right.permissions { flags.insert(.permissions) }
        if left.groupID != right.groupID { flags.insert(.groupID) }
        if left.userID != right.userID { flags.insert(.userID) }
        // A creation date is only compared when both sides actually have one.
        // A volume that does not keep birth times reports the epoch for every
        // item on it, so comparing one against a real date would flag every
        // file on such a volume as differing in a respect neither file system
        // can be asked about.
        if left.creationDate.isRecorded && right.creationDate.isRecorded
            && left.creationDate != right.creationDate {
            flags.insert(.creationDate)
        }
        if left.modificationDate != right.modificationDate {
            flags.insert(.modificationDate)
        }
        if !left.kind.isDirectory {
            if left.dataSize != right.dataSize { flags.insert(.dataSize) }
            if left.resourceSize != right.resourceSize { flags.insert(.resourceSize) }
        }
        return flags
    }
}
