# My Reader

A minimal iPad reader for PDF and Word documents and saved web pages, with highlights, search and Night/Sepia/Paper themes. SwiftUI, iOS 17+, iPad only. No accounts, no analytics, no third-party SDKs.

## Build
Open `MyPDFReader.xcodeproj` in Xcode, select your Apple Developer team under *Signing & Capabilities*, and run on an iPad or the iPad simulator.
(Bundle ID: `com.ingilab.mypdfreader` — the publisher must either use it with the same developer team or change it before creating the App Store Connect record.)

## Publishing
Everything for the App Store is in [`AppStore/`](AppStore):
- `CHECKLIST.md` — full step-by-step checklist (start here)
- `listing.md` — all store text, age rating / privacy answers, review notes
- `privacy-policy.html`, `support.html` — host these on a public HTTPS URL for the required Privacy Policy / Support URLs
- `Screenshots/` — 5 iPad 13" screenshots (2064×2752), ready to upload
- `SampleFiles/` — sample PDF/DOCX for the App Review attachment
