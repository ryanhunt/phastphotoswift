# FF-680W foreground Wi-Fi Start check

Build on a Mac with Xcode and XcodeGen. Use a development team and an unused
`HARNESS_BUNDLE_ID` in the git-ignored [harness configuration](../PhastPhotoHarness/Config/Local.xcconfig.example).
This example shares that setting with the regular harness. Choose a separate ID if both
apps need to stay installed. In this directory run `xcodegen generate`, open
`StartCheck.xcodeproj` and run StartCheck on an iPhone or iPad with iOS 18 or later.

The only package products are PhastPhotoWiFi and PhastPhotoProtocol. Allow Local Network.
The app browses the declared Bonjour service and uses the unicast Start watcher.
It has no multicast entitlement. Set the launch environment variable
`PHASTPHOTO_WIFI_START_TRACE=1` for handshake diagnostics.

1. Unplug the scanner's USB cable. Keep the scanner awake and on the same LAN as the phone.
   Select the desired scanner. The app checks INFO and reads the saved receiver.
2. If another receiver is saved, coordinate with its owner. Only use **Claim for test**
   if authorised to change the scanner's persistent destination. The app keeps the
   previous name privately per scanner. Do not delete the app before restoration.
   An empty slot requires firmware that accepts an empty name on restoration.
3. Tap **Wait for Start** and wait for Ready. Cancel without pressing and check the receiver again.
4. Load spare sheets, arm again, then press Start once. Wait for both sides of each sheet
   and release. The check decodes the JPEGs in memory and discards them. If the scanner
   signals an error and the listener remains ready, wait for steady lights and try another
   press. The watcher advances its transaction search across presses.
5. If you changed the destination, use **Restore previous receiver** and confirm the
   original value with **Read again**. If another receiver has taken over, leave it alone.
   No write occurs on cancellation or app exit. SNMP cannot guarantee atomic replacement.
