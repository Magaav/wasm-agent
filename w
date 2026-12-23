# wa-omni-installer: GitHub short URL for native Windows PowerShell and MSYS.
& {
    $ErrorActionPreference = 'Stop'
    if ($env:OS -ne 'Windows_NT' -or $env:PROCESSOR_ARCHITECTURE -ne 'AMD64') { throw 'windows_x64_required' }
    [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
    $url = 'https://github.com/Magaav/wasm-agent/releases/latest/download/install-windows.ps1'
    $bytes = (New-Object Net.WebClient).DownloadData($url)
    $hash = [BitConverter]::ToString([Security.Cryptography.SHA256]::Create().ComputeHash($bytes)).Replace('-', '')
    # Allow the exact published predecessor during the signed release transition.
    if ($hash -eq 'db0d9336b87ab719209510e38b196fa835c0d2978977a7af436e0d2d36d1a9a9') {
        Write-Warning 'Published installer predates vault setup. Run wa vault status and, only if missing, wa vault init.'
    } elseif ($hash -ne 'd96c458376a84c293815636e1837a0eb0a6f856fea5a0d42cfea8e05602478cf') {
        throw 'installer_hash_mismatch: GitHub Latest is not the reviewed Windows installer'
    }
    & ([scriptblock]::Create([Text.Encoding]::UTF8.GetString($bytes))) -Guest
}
