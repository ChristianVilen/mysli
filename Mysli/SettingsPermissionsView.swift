import Cocoa

final class SettingsPermissionsView: NSStackView {
    let permissionList: PermissionListView

    var controls: [NSView] { permissionList.controls }

    var searchDestinations: [SettingsSearchDestination] {
        permissionList.rows.map { row in
            SettingsSearchDestination(item: .init(page: .permissions, title: row.permission.title, detail: row.permission.explanation,
                                                  // The name before macOS 27.3, which many people still search for.
                                                  keywords: row.permission == .accessibility ? ["Accessibility"] : []),
                                      view: row.view, control: row.view.grantButton, isAvailable: { !row.view.isHidden })
        }
    }

    init(actions: PermissionActions) {
        permissionList = PermissionListView(actions: actions)
        super.init(frame: .zero)
        orientation = .vertical
        alignment = .leading
        spacing = 16
        SettingsLayout.add(SettingsLayout.page(title: "Permissions", subtitle: "Allow access for the features you use. Status updates while this page is open."), to: self)
        SettingsLayout.add(permissionList, to: self)
        SettingsLayout.add(SettingsNote("Turn on more tools to see their permissions."), to: self)
        SettingsLayout.add(SettingsNote("Meeting audio stays on this Mac. To create a summary, Mysli sends the transcript and any selected background file to your chosen AI tool."), to: self)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    func showRequired(_ required: RequiredPermissions) {
        permissionList.show(required.permissions)
    }
}
