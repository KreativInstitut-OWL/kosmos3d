# Renders the guides to PDF (A4) with Microsoft Edge:
#   guide.html    -> ../KOSMOS3D-Guide.pdf      (English)
#   guide.de.html -> ../KOSMOS3D-Anleitung.pdf  (German)
#   then *-Print.pdf: flattened copies for printers that reject the originals
$edge = "${env:ProgramFiles(x86)}\Microsoft\Edge\Application\msedge.exe"
$docs = (Resolve-Path "$PSScriptRoot\..").Path
foreach ($pair in @(@('guide.html', 'KOSMOS3D-Guide.pdf'), @('guide.de.html', 'KOSMOS3D-Anleitung.pdf'))) {
  $html = (Resolve-Path (Join-Path $PSScriptRoot $pair[0])).Path
  $pdf = Join-Path $docs $pair[1]
  & $edge --headless=new --disable-gpu --no-pdf-header-footer --virtual-time-budget=8000 "--print-to-pdf=$pdf" "file:///$($html.Replace([char]92,[char]47))"
}
# Print versions (one image per page, prints on every printer)
Start-Sleep -Seconds 3
python "$PSScriptRoot\flatten.py"
