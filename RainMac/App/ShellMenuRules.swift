// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import AppKit

/// Validation for the shell commands added to the main menu.
/// `AppDelegate.validateUserInterfaceItem` calls this for those selectors.
enum ShellMenuRules {
    struct Context: Equatable {
        var hasBrowser = false
        var isPrivate = false
        var suspended = false
        var sidebarCollapsed = false
        var canFind = false
        var canReset = false
        var canReplace = false
        var tabCount = 0
        var canRenameSpace = false
        var canMakeSpace = false
    }

    static func sidebarTitle(collapsed: Bool) -> String {
        collapsed ? "Show Sidebar" : "Hide Sidebar"
    }

    static func allows(_ action: Selector, tag: Int, in context: Context) -> Bool {
        guard context.hasBrowser, !context.suspended else { return false }
        switch action {
        case #selector(AppDelegate.toggleSidebar(_:)):
            return true
        case #selector(AppDelegate.findInPage(_:)),
             #selector(AppDelegate.findNext(_:)),
             #selector(AppDelegate.findPrevious(_:)),
             #selector(AppDelegate.useSelectionForFind(_:)):
            return context.canFind
        case #selector(AppDelegate.resetPinnedAddress(_:)):
            return !context.isPrivate && context.canReset
        case #selector(AppDelegate.replacePinnedAddress(_:)):
            return !context.isPrivate && context.canReplace
        case #selector(AppDelegate.selectTabAtIndex(_:)):
            guard context.tabCount > 0 else { return false }
            if tag == 8 { return true }
            return (0..<8).contains(tag) && tag < context.tabCount
        case #selector(AppDelegate.renameCurrentSpace(_:)):
            return !context.isPrivate && context.canRenameSpace
        case #selector(AppDelegate.makeNewSpace(_:)):
            return !context.isPrivate && context.canMakeSpace
        default:
            return false
        }
    }
}
