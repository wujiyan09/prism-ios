# Prism

A native SwiftUI study app for iPad and iPhone, built for the HKDSE (ICT, Mathematics, 中文).

Prism started as a companion to my [S5 ICT learning portal](https://wujiyan09.ct.ws/ict/) and grew into one place for daily revision: textbook chapters, chapter quizzes, DSE past papers, a daily practice paper, and handwritten notes with Apple Pencil.

## Features

- **Learn:** ICT textbook chapters and Maths content, downloaded at runtime.
- **Practice:** MC quizzes by chapter, accuracy by topic and chapter, recently opened practice.
- **DSE past papers:** papers and marking schemes, plus HKCEE questions by topic and school papers.
- **Daily paper:** a daily practice paper (ICT, Maths Core, M2, Physics, Chemistry) with key points, worked examples and split-screen scratch paper. Format: [`daily/SCHEMA.md`](https://github.com/wujiyan09/ict-portal/blob/main/daily/SCHEMA.md).
- **Notes and ink:** documents with ink, images and text, a custom pen engine, pen presets, PDF pages and scratch paper.
- **AI study help:** optional DeepSeek integration with an editable system prompt.
- **Sync:** Google account sign-in and Drive backup.
- **Bilingual UI:** English and 中文.

## Tech

- SwiftUI, iOS 17+ (Liquid Glass on iOS 26)
- [SwiftMath](https://github.com/mgriebling/SwiftMath) for LaTeX math rendering
- XcodeGen (`project.yml`), GitHub Actions for build and UI tests
- Built with the help of AI coding tools

No textbook material is stored in this repository; content is downloaded at runtime.

## Building

1. `cp Secrets.example.swift Sources/Secrets.swift` and fill in the values (gitignored).
2. `xcodegen generate`, then open `ICT.xcodeproj`.

CI builds every push to `main`. Build artifacts are not published.

## Status

In active development and used daily by the author for S5 revision. A notes-only spin-off, **Nodus**, shares the ink engine.
