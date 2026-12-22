# RELEASING.md

Read this when cutting a release; the reader is the maintainer, at the Mac holding the signing identities.

1. Set `KERNOVA_MARKETING_VERSION` in `Config/Base.xcconfig` to `CHANGELOG.md`'s top heading.
2. Regenerate both wizard catalogs: `swift Tools/regen-restore-image-catalog.swift` and `swift Tools/regen-linux-image-catalog.swift`.
3. Correct README.md's Features section against `CHANGELOG.md`'s top section.
4. In Xcode, **Product → Archive** on the Kernova scheme, then **Distribute App → App Store Connect → Distribute**.
5. Tag the archived commit and push the tag: `git tag -a v<version> -m "Kernova <version>, build <number>"`, then `git push origin v<version>`.
6. In `CHANGELOG.md`, rewrite the top section's first line to say where the release went, with its build number and date, and open `## <next version>` above it. The build number is the archived commit's count, so this commit comes after the archive.
7. Once that commit is on `main`, publish the GitHub Release: `gh release create v<version> --verify-tag --title "Kernova <version>" --notes-file <file>`. The notes are a one-minute read, not the changelog section: where the build went, the highlights, what to do after updating, and a link to the version's section of `CHANGELOG.md` on `main`, since the tag's copy predates step 6. Attach no app: a build signed for App Store Connect doesn't run as a direct download.
