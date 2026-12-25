# LUT resources — expanded 2026-10-31

## Sources and retained originals

Sony official cinema site: https://sony-cinematography.com/resources/luts/
- s709: https://77snszqv.media.zestyio.com/Slog3-S-Gamut3.Cine_To_s709_V200.zip — saved `sony-s709.zip`; intact retry also retained as `sony-s709-retry.zip`.
- BURANO Vintage: https://77snszqv.media.zestyio.com/SL3SG3CtoVintage_709.cube.zip — saved `sony-vintage.zip`.
- Complete source page retained as `sony-luts.html`, extracted text `sony-luts.txt`.
- Source identifies BURANO collection as matching the internal camera LUTs. These are not A7C II-specific LUTs.

Fujifilm official LUT page: https://fujifilm-x.com/global/support/download/lut/
- GFX ETERNA 55 v1.10, page dated 2026-04-16: https://dl.fujifilm-x.com/support/lut/gfx-eterna-55-3d-lut-v110.zip
- Original `gfx-eterna-55-3d-lut-v110.zip` and full extracted package, including all original overview PDFs, retained in `fujifilm/`.
- Complete source page retained as `fujifilm-lut-page.html` and `.txt`.
- White paper v1.01 (2026-02-06): https://dl.fujifilm-x.com/support/lut/GFX_ETERNA_WhitePaper_260206_v101.pdf — PDF and extracted text retained.

## Input / output / domain

`manifest.json` holds exact absolute LUT paths, SHA-256 hashes, grid sizes, row counts, full header text, input/output declarations, and archive hashes. Numeric rows validated as exactly grid³; output samples for each selected cube lie within 0–1.

- Sony s709 and Vintage: 33³; input **S-Log3 / S-Gamut3.Cine**; header says output **Rec.709**. A specific display gamma is not stated in the fetched CUBE or source page. Do not silently interpret the table output as sRGB or assume that “Rec.709” alone establishes a particular display EOTF.
- Fuji Classic Chrome, Classic Neg., ASTIA selected **65Grid/F-Log2**, not F-Log2C: 65³; header says **F-Log2 / F-Gamut -> named Film Simulation / ITU-R BT.709**. Package overview confirms output BT.709 gamut. White paper p13 recommends a **Rec.709, D65, Gamma 2.2 monitor**. This is evidence for a viewing assumption; it is not an explicit sRGB output declaration.
- v3.12 keeps only the two user-selected Fujifilm looks: **CLASSIC-CHROME** (`C.CHROME`) and **CLASSIC-Neg.** (`C.NEG.`). The other eight F-Log2 film-simulation cubes remain in the retained source material but are not bundled.
- The selected files omit DOMAIN_MIN/MAX. CUBE's default normalized input domain is [0,1]³; the omission is recorded separately from an explicit declaration.
- Applying Fuji to Sony footage requires a preceding S-Log3/S-Gamut3.Cine -> scene linear -> F-Gamut/F-Log2 adaptation. Feeding Sony log values directly to Fuji cubes is wrong. Cross-camera look transfer is an experimental approximation, not a reproduction of Fuji sensor color science.

## FL2 and FL3

- v3.14 uses the six `ST / FL / FL2 / FL3` comparison sheets in `research/editor/calibration/reference-a7c2-fl23/`. FL2/FL3 are SIFT-registered to the ST quadrant and fitted as low-order RGB residuals.
- Leave-one-scene-out mean DeltaE2000 is 4.043 for FL2 and 4.607 for FL3.
- Runtime chain: S-Log3 -> corrected S709 linear sRGB -> encoded sRGB -> ST-to-FL residual -> linear sRGB. This is an approximation over the S709 base, not a full Adobe Camera Raw DCP renderer.
- The supplied `Camera FL2` / `Camera FL3` DCPs were also validated in Adobe Camera Raw. Camera Raw applied the profiles to A7C2 RAW and emitted `CameraProfile="Camera FL2/FL3"` in XMP. Those renders are retained under `artifacts/fl23-research/acr-targets/`.
- A full DCP target calibration still requires same-shot RAW + S-Log3 HIF pairs. The currently available ARW/HIF test pair is not an S-Log3 HIF source, so it cannot be substituted silently.

## DaVinci Resolve creative LUT trial

- v3.13 tested five creative LUTs installed by the user's local DaVinci Resolve:
  - `Sony/SLog3SGamut3.CineToLC-709.cube`
  - `Sony/SLog3SGamut3.CineToLC-709TypeA.cube`
  - `Sony/SLog3SGamut3.CineToCine+709.cube`
  - `Film Looks/Rec709 Kodak 2383 D65.cube`
  - `Film Looks/Rec709 Fujifilm 3513DI D65.cube`
- v3.14 retains `Cine+709` and `Kodak 2383 D65`; LC-709, LC-709 Type A and Fujifilm 3513DI are moved out after user testing.
- Sony LookProfile files directly consume full-range encoded S-Log3/S-Gamut3.Cine and are interpreted as Rec.709 display output at Gamma 2.4.
- Resolve Film Look files declare Cineon Log input and Rec.709 Gamma 2.4 display output. They receive: SLog3 decode -> linear S-Gamut3.Cine to Rec.709 -> Cineon -> Film Look.
- Resolve's original source files remain under `/Library/Application Support/Blackmagic Design/DaVinci Resolve/LUT`; the App bundles only generated 65-grid linear-sRGB tables for a personal prototype. Their use here is not a claim of redistribution rights or camera-identical color.

## Kodak print-film emulation

- Source: Juan Melara, <https://juanmelara.com.au/blog/print-film-emulation-luts-for-download>.
- Selected original 33-grid tables: `Rec709_Kodak_2383_D65.cube` and `Rec709_Kodak_2393_D65.cube`, retained with the source archive and research report under `artifacts/log-expansion/kodak-resources/`.
- Preparation route: S-Log3 decode -> linear S-Gamut3.Cine -> Rec.709 -> Cineon -> original print cube -> linear sRGB with a documented Gamma 2.4 monitoring assumption.
- These are third-party print-film emulations by Juan Melara, not Kodak official LUTs and not Portra/Gold negative-film emulations. The downloaded archive has no separate redistribution license; this use is for the user's personal offline app bundle.
- The source report records negative-component legalization and cube-domain clipping. Numeric validity and contact-sheet review are not a claim that a digital-camera CST reproduces a Kodak negative stock.

## License / terms preservation and limits

Neither the two Sony ZIPs, the Fuji ZIP, nor the Kodak-emulation ZIP includes a separate LUT redistribution license. No LUT-specific grant for distributing these tables was found in the retrieved download pages. The complete original archives and bundled documentation are preserved; no permission to redistribute should be inferred from public download availability. The expanded app is a personal, uncirculated prototype.

Fujifilm page links to https://www.fujifilm.com/terms_of_use/ (redirecting to the slashless URL); full terms HTML and extracted text retained as `fujifilm-terms.html` and `.txt`. These general website terms are not a LUT-specific redistribution license. The LUT page separately instructs downloading, unzipping and importing CUBE files into video editing software.

Sony page links to https://electronics.sony.com/terms-conditions . Fetch attempt returned HTTP 403, so the actual terms could not be preserved. Sony pro regional LUT pages also returned HTTP 403. Sony official cinema page and raw official CDN archives succeeded. This resource collection supports the requested local offline trial; app bundling licensing remains unverified.
