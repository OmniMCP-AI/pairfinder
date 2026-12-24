import Foundation
import Darwin
import PaneNavigation

let share = SMBShareAddress("  smb://nas.example.test/Project%20Files  ")
precondition(share?.host == "nas.example.test")
precondition(share?.url.absoluteString == "smb://nas.example.test/Project%20Files")
precondition(SMBShareAddress("smb://192.0.2.1/Share") != nil)
precondition(SMBShareAddress("SMB://[2001:db8::1]/Share/") != nil)

for invalid in [
    "https://nas.example.test/Share",
    "smb://nas.example.test",
    "smb:///Share",
    "smb://user:password@nas.example.test/Share",
    "smb://user@nas.example.test/Share",
    "smb://user%40nas.example.test/Share",
    "smb://nas.example.test/Share?password=bad",
    "smb://nas.example.test/Share#fragment",
    "smb://nas.example.test/Share/Folder",
    "smb://nas.example.test/Share%2FFolder",
    "smb://nas.example.test/%2e%2e",
    "smb://nas.example.test/Share%00",
] {
    precondition(SMBShareAddress(invalid) == nil)
}

precondition(SMBMountOutcome(status: 0, paths: ["/Volumes/Project Files-1"]) == .mounted("/Volumes/Project Files-1"))
precondition(SMBMountOutcome(status: -128, paths: []) == .cancelled)
precondition(SMBMountOutcome(status: EACCES, paths: []) == .permissionDenied)
precondition(SMBMountOutcome(status: ENETUNREACH, paths: []) == .unreachable)
precondition(SMBMountOutcome(status: EEXIST, paths: []) == .browseVolumes)
precondition(SMBMountOutcome(status: 0, paths: []) == .browseVolumes)
precondition(SMBMountOutcome(status: 0, paths: ["relative"]) == .browseVolumes)
precondition(SMBMountOutcome(status: 0, paths: ["/Volumes/One", "/Volumes/Two"]) == .browseVolumes)

var connection = SMBPaneConnection(address: share!, mountPath: "/Volumes/Project Files")
let folder = Data("/Volumes/Project Files/Subfolder".utf8)
precondition(connection.contains(folder))
precondition(!connection.contains(Data("/Volumes/Project Files Archive".utf8)))
precondition(!connection.matchesMount(at: "/Volumes/Another Share"))
precondition(!connection.matchesMount(at: "/Volumes/Project Files/Subfolder"))
precondition(connection.matchesMount(at: "/Volumes/Project Files/"))
precondition(connection.address.url.absoluteString == "smb://nas.example.test/Project%20Files")

connection = SMBPaneConnection(address: connection.address, mountPath: "/Volumes/Project Files-1")
precondition(!connection.contains(folder))
precondition(connection.contains(Data("/Volumes/Project Files-1".utf8)))

var mount: statfs = .init()
let mountPath = "/Volumes/Working Disk"
withUnsafeMutableBytes(of: &mount.f_mntonname) { $0.copyBytes(from: mountPath.utf8) }
precondition(LocalSpaceVolume.visibleLocalMount(mount) == nil)
mount.f_flags = UInt32(MNT_LOCAL | MNT_DONTBROWSE)
precondition(LocalSpaceVolume.visibleLocalMount(mount) == nil)
mount.f_flags = UInt32(MNT_LOCAL)
precondition(LocalSpaceVolume.visibleLocalMount(mount)?.path == mountPath)
mount.f_mntonname.0 = 0
precondition(LocalSpaceVolume.visibleLocalMount(mount) == nil)

let startup = LocalSpaceVolume.mounted().startup
precondition(startup?.url.path == "/")
precondition(startup?.counters() != nil)
print("SMB address, mount outcome, reconnect, and local free-space discovery checks passed")
