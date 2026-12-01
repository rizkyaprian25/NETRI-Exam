<#
.SYNOPSIS
Skrip otomatisasi build, penandatanganan (v1+v2+v3), audit biner, dan pembaruan metadata rilis NETRI Exam.
#>

[CmdletBinding()]
param()

$ErrorActionPreference = "Stop"

# Tentukan direktori root proyek berdasarkan lokasi skrip
$ScriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
$ProjectRoot = Split-Path -Parent $ScriptDir
Set-Location $ProjectRoot

Write-Host "=== Memulai Build Rilis Otomatis NETRI Exam ===" -ForegroundColor Cyan

# 1. Baca versionName dan versionCode dari pubspec.yaml
$PubspecPath = Join-Path $ProjectRoot "pubspec.yaml"
if (-not (Test-Path $PubspecPath)) {
    throw "Berkas pubspec.yaml tidak ditemukan di $PubspecPath"
}

$PubspecContent = Get-Content -Path $PubspecPath -Raw
if ($PubspecContent -notmatch "(?m)^version:\s*([0-9]+\.[0-9]+\.[0-9]+)\+([0-9]+)\s*$") {
    throw "Format version (contoh: 1.2.1+3) tidak ditemukan di pubspec.yaml"
}
$VersionName = $Matches[1]
$VersionCode = [int]$Matches[2]
Write-Host "[1/8] Versi terdeteksi: v$VersionName (versionCode=$VersionCode)" -ForegroundColor Green

# 2. Baca konfigurasi keystore rilis dari android/key.properties tanpa mencetak kredensial
$KeyPropsPath = Join-Path $ProjectRoot "android\key.properties"
if (-not (Test-Path $KeyPropsPath)) {
    throw "Berkas android/key.properties tidak ditemukan. Siapkan keystore rilis terlebih dahulu."
}

$KeyProps = @{}
foreach ($Line in (Get-Content -Path $KeyPropsPath)) {
    $Trimmed = $Line.Trim()
    if ([string]::IsNullOrWhiteSpace($Trimmed) -or $Trimmed.StartsWith("#")) {
        continue
    }
    $EqIdx = $Trimmed.IndexOf("=")
    if ($EqIdx -gt 0) {
        $K = $Trimmed.Substring(0, $EqIdx).Trim()
        $V = $Trimmed.Substring($EqIdx + 1).Trim()
        $KeyProps[$K] = $V
    }
}

foreach ($RequiredKey in @("storeFile", "keyAlias", "storePassword", "keyPassword")) {
    if ([string]::IsNullOrWhiteSpace($KeyProps[$RequiredKey])) {
        throw "Kunci '$RequiredKey' belum terisi di android/key.properties"
    }
}

$RawStoreFile = $KeyProps["storeFile"]
$KeystorePath = if ([System.IO.Path]::IsPathRooted($RawStoreFile)) {
    $RawStoreFile
} else {
    $CandidateApp = Join-Path $ProjectRoot "android\app\$RawStoreFile"
    $CandidateAndroid = Join-Path $ProjectRoot "android\$RawStoreFile"
    if (Test-Path $CandidateApp) { $CandidateApp }
    elseif (Test-Path $CandidateAndroid) { $CandidateAndroid }
    else { Join-Path $ProjectRoot $RawStoreFile }
}

if (-not (Test-Path $KeystorePath)) {
    throw "Berkas keystore tidak ditemukan di $KeystorePath"
}
Write-Host "[2/8] Keystore rilis terverifikasi (alias: $($KeyProps['keyAlias']))." -ForegroundColor Green

# 3. Pilih Android SDK build-tools stabil (prioritas 36.0.0, hindari versi 37+ jika versi 36.* tersedia)
$SdkRootCandidates = @(
    @(
        $env:ANDROID_HOME,
        $env:ANDROID_SDK_ROOT,
        (Join-Path $env:LOCALAPPDATA "Android\Sdk")
    ) | Where-Object {
        -not [string]::IsNullOrWhiteSpace($_) -and (Test-Path (Join-Path $_ "build-tools"))
    }
)

if ($SdkRootCandidates.Count -eq 0) {
    throw "Android SDK dengan direktori build-tools tidak ditemukan. Pastikan ANDROID_HOME atau LocalAppData\Android\Sdk tersedia."
}

$BuildToolsBase = Join-Path $SdkRootCandidates[0] "build-tools"
if (-not (Test-Path $BuildToolsBase)) {
    throw "Direktori build-tools tidak ditemukan di $BuildToolsBase"
}

$AllBuildTools = Get-ChildItem -Path $BuildToolsBase -Directory
$SelectedBuildTools = $AllBuildTools | Where-Object { $_.Name -eq "36.0.0" } | Select-Object -First 1
if (-not $SelectedBuildTools) {
    $SelectedBuildTools = $AllBuildTools | Where-Object { $_.Name -match "^36\." } | Sort-Object Name -Descending | Select-Object -First 1
}
if (-not $SelectedBuildTools) {
    $SelectedBuildTools = $AllBuildTools | Where-Object { $_.Name -match "^35\." } | Sort-Object Name -Descending | Select-Object -First 1
}
if (-not $SelectedBuildTools) {
    $SelectedBuildTools = $AllBuildTools | Sort-Object Name -Descending | Select-Object -First 1
}

if (-not $SelectedBuildTools) {
    throw "Tidak ada versi Android build-tools yang terpasang di $BuildToolsBase"
}

$BtPath = $SelectedBuildTools.FullName
$ZipAlignExe = Join-Path $BtPath "zipalign.exe"
$ApkSignerBat = Join-Path $BtPath "apksigner.bat"
$Aapt2Exe = Join-Path $BtPath "aapt2.exe"

foreach ($Tool in @($ZipAlignExe, $ApkSignerBat, $Aapt2Exe)) {
    if (-not (Test-Path $Tool)) {
        throw "Perkakas SDK tidak ditemukan: $Tool"
    }
}
Write-Host "[3/8] Menggunakan Android build-tools: $($SelectedBuildTools.Name)" -ForegroundColor Green

# 4. Jalankan Quality Gate: flutter analyze dan flutter test
Write-Host "[4/8] Menjalankan flutter analyze..." -ForegroundColor Cyan
flutter analyze
if ($LASTEXITCODE -ne 0) {
    throw "flutter analyze gagal dengan kode keluar $LASTEXITCODE"
}

Write-Host "[4/8] Menjalankan flutter test..." -ForegroundColor Cyan
flutter test
if ($LASTEXITCODE -ne 0) {
    throw "flutter test gagal dengan kode keluar $LASTEXITCODE"
}

# 5. Bangun APK rilis khusus arsitektur ARM nyata (32-bit dan 64-bit)
Write-Host "[5/8] Membangun APK rilis ARM (android-arm,android-arm64)..." -ForegroundColor Cyan
flutter build apk --release --target-platform android-arm,android-arm64
if ($LASTEXITCODE -ne 0) {
    throw "flutter build apk gagal dengan kode keluar $LASTEXITCODE"
}

$ApkOutputDir = Join-Path $ProjectRoot "build\app\outputs\flutter-apk"
$RawReleaseApk = Join-Path $ApkOutputDir "app-release.apk"
if (-not (Test-Path $RawReleaseApk)) {
    throw "Hasil build $RawReleaseApk tidak ditemukan"
}

# 6. Lakukan zipalign -p 4 dan penandatanganan ulang v1 + v2 + v3 untuk kompatibilitas lintas versi Android
Write-Host "[6/8] Menjalankan zipalign dan penandatanganan v1+v2+v3..." -ForegroundColor Cyan
$AlignedTempApk = Join-Path $ApkOutputDir "app-release-aligned-temp.apk"
$VersionedApkName = "NETRI-Exam-v$VersionName.apk"
$VersionedApkPath = Join-Path $ApkOutputDir $VersionedApkName
$VersionedIdsigPath = "$VersionedApkPath.idsig"

if (Test-Path $AlignedTempApk) { Remove-Item -Force $AlignedTempApk }
if (Test-Path $VersionedIdsigPath) { Remove-Item -Force $VersionedIdsigPath }

& $ZipAlignExe -f -p 4 $RawReleaseApk $AlignedTempApk
if ($LASTEXITCODE -ne 0) {
    throw "zipalign gagal dengan kode keluar $LASTEXITCODE"
}

& $ApkSignerBat sign `
    --ks $KeystorePath `
    --ks-key-alias $KeyProps["keyAlias"] `
    --ks-pass ("pass:" + $KeyProps["storePassword"]) `
    --key-pass ("pass:" + $KeyProps["keyPassword"]) `
    --min-sdk-version 18 `
    --v1-signing-enabled true `
    --v2-signing-enabled true `
    --v3-signing-enabled true `
    --v4-signing-enabled false `
    --out $VersionedApkPath `
    $AlignedTempApk
if ($LASTEXITCODE -ne 0) {
    throw "apksigner sign gagal dengan kode keluar $LASTEXITCODE"
}

# Salin APK terverifikasi kembali ke app-release.apk dan bersihkan berkas sementara
Copy-Item -Path $VersionedApkPath -Destination $RawReleaseApk -Force
if (Test-Path $AlignedTempApk) { Remove-Item -Force $AlignedTempApk }
if (Test-Path $VersionedIdsigPath) { Remove-Item -Force $VersionedIdsigPath }

# 7. Audit biner otomatis (tanda tangan v1-v3, metadata SDK, serta verifikasi nol x86/x86_64)
Write-Host "[7/8] Menjalankan audit biner APK..." -ForegroundColor Cyan
$VerifyOutput = (& $ApkSignerBat verify --verbose --min-sdk-version 18 --print-certs $VersionedApkPath) -join "`n"
if ($LASTEXITCODE -ne 0) {
    throw "apksigner verify gagal dengan kode keluar $LASTEXITCODE"
}

foreach ($SchemeCheck in @(
    "Verified using v1 scheme (JAR signing): true",
    "Verified using v2 scheme (APK Signature Scheme v2): true",
    "Verified using v3 scheme (APK Signature Scheme v3): true"
)) {
    if ($VerifyOutput -notmatch [regex]::Escape($SchemeCheck)) {
        throw "Audit tanda tangan gagal: tidak ditemukan '$SchemeCheck'"
    }
}

if ($VerifyOutput -notmatch "certificate SHA-256 digest:\s*([a-fA-F0-9]{64})") {
    throw "Gagal mengekstrak SHA-256 sertifikat dari output apksigner"
}
$CertSha256 = $Matches[1].ToLowerInvariant()

$BadgingOutput = (& $Aapt2Exe dump badging $VersionedApkPath) -join "`n"
if ($LASTEXITCODE -ne 0) {
    throw "aapt2 dump badging gagal dengan kode keluar $LASTEXITCODE"
}

if ($BadgingOutput -notmatch "minSdkVersion:'24'") {
    throw "Audit SDK gagal: minSdkVersion bukan 24"
}
if ($BadgingOutput -notmatch "targetSdkVersion:'34'") {
    throw "Audit SDK gagal: targetSdkVersion bukan 34"
}

$NativeCodeLine = ($BadgingOutput -split "`n" | Where-Object { $_ -match "^native-code:" } | Select-Object -First 1)
if (-not $NativeCodeLine) {
    throw "Audit ABI gagal: baris native-code tidak ditemukan pada aapt2 dump badging"
}
if ($NativeCodeLine -notmatch "arm64-v8a" -or $NativeCodeLine -notmatch "armeabi-v7a") {
    throw "Audit ABI gagal: arsitektur ARM tidak lengkap ($NativeCodeLine)"
}
if ($NativeCodeLine -match "x86") {
    throw "Audit ABI gagal: masih terdeteksi arsitektur x86/x86_64 ($NativeCodeLine)"
}

Add-Type -AssemblyName System.IO.Compression.FileSystem
$Zip = [System.IO.Compression.ZipFile]::OpenRead($VersionedApkPath)
try {
    $X86Entries = @($Zip.Entries | Where-Object { $_.FullName -like "lib/x86*" })
    if ($X86Entries.Count -gt 0) {
        $EntryNames = ($X86Entries | ForEach-Object { $_.FullName }) -join ", "
        throw "Audit isi APK gagal: ditemukan $($X86Entries.Count) berkas x86/x86_64 ($EntryNames)"
    }
} finally {
    $Zip.Dispose()
}

Write-Host "    - Skema v1/v2/v3: VALID | Cert SHA-256: $CertSha256" -ForegroundColor Green
Write-Host "    - $NativeCodeLine (0 berkas x86/x86_64)" -ForegroundColor Green

# 8. Hitung checksum APK dan perbarui docs/release.json
Write-Host "[8/8] Memperbarui docs/release.json..." -ForegroundColor Cyan
$ApkHash = (Get-FileHash -Path $VersionedApkPath -Algorithm SHA256).Hash.ToLowerInvariant()
$ApkSizeBytes = (Get-Item -Path $VersionedApkPath).Length
$ApkSizeMb = [Math]::Round($ApkSizeBytes / 1MB, 1)
$ReleaseDate = (Get-Date).ToString("yyyy-MM-dd")

$DocsDir = Join-Path $ProjectRoot "docs"
if (-not (Test-Path $DocsDir)) {
    New-Item -ItemType Directory -Path $DocsDir | Out-Null
}
$ReleaseJsonPath = Join-Path $DocsDir "release.json"

$ReleaseMetadata = [ordered]@{
    appName         = "Exam NETRI"
    packageId       = "com.netri.exam.netri_exam"
    versionName     = $VersionName
    versionCode     = $VersionCode
    minAndroid      = "Android 7.0+ (API 24)"
    targetSdk       = 34
    abis            = @("arm64-v8a", "armeabi-v7a")
    fileName        = $VersionedApkName
    sizeBytes       = $ApkSizeBytes
    sizeMb          = $ApkSizeMb
    apkSha256       = $ApkHash
    certSha256      = $CertSha256
    releaseDate     = $ReleaseDate
    downloadUrl     = "https://github.com/rizkyaprian25/NETRI-Exam/releases/download/v$VersionName/$VersionedApkName"
    releasesPageUrl = "https://github.com/rizkyaprian25/NETRI-Exam/releases"
}

$JsonContent = ($ReleaseMetadata | ConvertTo-Json -Depth 4) + "`n"
$Utf8NoBom = New-Object System.Text.UTF8Encoding $false
[System.IO.File]::WriteAllText($ReleaseJsonPath, $JsonContent, $Utf8NoBom)

Write-Host ""
Write-Host "=== BUILD RILIS SUKSES & TERVERIFIKASI ===" -ForegroundColor Green
Write-Host "Berkas APK     : $VersionedApkPath ($ApkSizeMb MB / $ApkSizeBytes byte)"
Write-Host "APK SHA-256    : $ApkHash"
Write-Host "Cert SHA-256   : $CertSha256"
Write-Host "Metadata Web   : $ReleaseJsonPath"
Write-Host "Langkah Lanjut : Unggah '$VersionedApkName' ke GitHub Releases dengan tag 'v$VersionName'." -ForegroundColor Yellow
