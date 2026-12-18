# App Store release checklist — My Reader (iPad, v1.0)

## A. Done in the project (by Claude)
- [x] Release build compiles; archive builds and signs (team FV24QR2JQT, bundle id `com.ingilab.mypdfreader`)
- [x] App icon: 1024×1024, no transparency
- [x] Display name, version 1.0 / build 1, min iOS 17
- [x] Privacy manifest `Sources/PrivacyInfo.xcprivacy` (no tracking, no data collected; declares UserDefaults + file-timestamp API reasons — required by Apple since 2024)
- [x] `ITSAppUsesNonExemptEncryption = NO` (skips export-compliance prompt)
- [x] App category: Productivity
- [x] No permission prompts needed (no camera/photos/location/mic) → no usage-description strings required
- [x] iPad orientations / multitasking enabled (required for iPad apps)
- [x] Store text drafted: `listing.md` (name, subtitle, keywords, description, review notes, age rating + privacy answers)
- [x] Privacy policy + support pages drafted: `privacy-policy.html`, `support.html`
- [x] Removed misleading keyword ("epub") — unsupported features in metadata cause rejection

## B. Needs YOU (account/identity/legal — can't be done for you)
- [ ] Apple Developer Program membership active ($99/yr) — developer.apple.com/programs
- [x] Contact email set in `privacy-policy.html` and `support.html` (inqilabhuseynzada@gmail.com)
- [ ] Host both pages at public HTTPS URLs (GitHub Pages / Netlify / your site) → needed for Privacy Policy URL + Support URL
- [ ] Agreements, Tax & Banking completed in App Store Connect (even for a free app: Paid Apps agreement only needed if paid)
- [ ] Create the app in App Store Connect → My Apps → + → New App: platform iOS, name, primary language, bundle ID `com.ingilab.mypdfreader`, SKU (any unique string). Check the name is available.
- [x] Screenshots captured (iPad Pro 13" simulator, 2064×2752) in `Screenshots/` — 5 images: library, highlights, highlights panel, search, Night theme. Upload them as-is (order 1→5).
- [ ] Fill listing from `listing.md`; set Price, Availability (countries), Copyright
- [ ] App Privacy: "Data Not Collected"
- [ ] Age rating questionnaire (note: unrestricted web access = Yes)
- [x] Sample files for App Review attachment in `SampleFiles/` (attach `Slow Reading.pdf`)

## C. Upload & submit
- [ ] Xcode → Product ▸ Destination "Any iOS Device" → Product ▸ Archive → Distribute App ▸ App Store Connect ▸ Upload
- [ ] Wait for build to process (~10–30 min) → TestFlight: install on a real iPad and test the full flow once
- [ ] App Store Connect → version 1.0 → select the build → Add for Review → Submit
- [ ] Choose release method (manual / automatic) → typical review: 24–48 h

## D. Recommended real-device test before submitting
- [ ] Open PDF, password PDF, .docx, .doc; highlight; undo; search; export highlights
- [ ] Add a folder from iCloud Drive; relaunch and confirm it still opens and remembers position
- [ ] Save a web page (also try an invalid URL and airplane mode → error shows)
- [ ] Rotate, Split View / Slide Over, dark mode
- [ ] Large (100+ MB) PDF doesn't crash

## E. Common rejection reasons to avoid
- Broken/placeholder URLs for support or privacy policy (2.1/5.1.1)
- Screenshots not showing the real app (2.3)
- Crash on launch or on opening a file (2.1) → give reviewers a sample file
- Metadata mentioning unsupported features or other platforms (2.3)
