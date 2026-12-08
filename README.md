# DiskScope for macOS 27+

DiskScope scans file metadata to show which folders and files take up space.
It does not write to the folders it scans.

## Build and launch

DiskScope requires macOS 27 or later.
Build it with Xcode 27 or later.
The Mac app builds without third-party dependencies and uses ad hoc signing.

Open `DiskScope.xcodeproj` in Xcode.
Select the **DiskScope** scheme and **My Mac**, then choose **Product > Run**.
Choose **Product > Test** to run the fixture and native UI tests.

To build from Terminal, run the following command from this project directory.

```sh
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer xcodebuild \
  -project DiskScope.xcodeproj -scheme DiskScope -configuration Release \
  -destination 'generic/platform=macOS' -derivedDataPath ./Build build
open ./Build/Build/Products/Release/DiskScope.app
```

## Scan a volume or folder

Select a volume in the sidebar or click **Choose Folder…**.
Double-click a folder row or select it and press Return to open it in the scan results.
Double-click a file row or select it and press Return to reveal it in Finder.
Use **Rescan** to update the results after files change.
Volume scans continue in the background when you switch volumes.
The sidebar marks each volume that is still scanning.
**Cancel Scan** stops the scan you are viewing and keeps its last completed result when available.

DiskScope uses your account's file permissions.
If macOS or workplace policy blocks access to a drive or folder, choose a folder you can read.
The local app target keeps App Sandbox off so it can scan mounted volumes that your account can read.
macOS privacy controls still apply and you can leave them at their current settings.
Follow workplace policy before changing any privacy settings, including Full Disk Access.

## Scan a Linux host over SSH

Choose **Connect to SSH Host…**, enter your SSH alias, then click **Connect**.
Select a remote volume from the host's section in the sidebar.
To scan one directory, open **SSH Host > Choose Remote Folder…** and enter its absolute Linux path.
Open folders in the results as you would for a local scan.
Activate a remote file to copy its path, or click **Copy Remote Path** to copy the current folder's path.
Use **Refresh Volumes** to update capacities and detect mount changes on the connected host.

DiskScope uses the Mac's OpenSSH configuration.
The host must run Linux and Python 3.8 or later.
DiskScope requires an existing trusted host key and SSH authentication that can run without a prompt.
It sends a read-only scan helper through SSH for each request.
The helper reads filesystem metadata with your SSH account's permissions and returns the scan results.
It leaves no installed files on the host.

## How DiskScope measures size

DiskScope sums logical file sizes and reports the number of files and folders it could scan.
Logical size measures the bytes a file appears to contain, including any sparse regions.
The table shows all scanned direct subfolders and up to 50 of the largest files directly in the current folder.
The totals include smaller files that the table omits.

**Share of Drive** divides each entry's logical size by the total capacity of the volume that contains the scan root.
This capacity stays the same as you move through the scan results.
If the filesystem cannot report the capacity, the share column shows a dash.

The sidebar shows used and free space from the filesystem.
APFS volumes can share capacity.
Snapshots, clones, compression, and permissions can cause the scan totals to differ from the sidebar's usage.
On a split APFS startup disk, **Startup Data** shows the Data volume for the startup disk when macOS identifies it.
The scanner includes accessible hidden files and package contents, and skips symbolic links, nested mounts, and entries it cannot read.
