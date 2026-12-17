# Re-runs the audit mutations against tools/audit.nu and checks each is caught.
# Each case: file to touch, literal to replace, literal to put in, substring the
# audit is expected to print, and the exit code it must return.
$ErrorActionPreference = 'Stop'
$root = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
Set-Location $root

$cases = @(
    @{ id = 'm1-wire-key'; file = 'src/lsp_types.c3'; from = 'DocumentUri uri @Json("uri")'; to = 'DocumentUri uri @Json("uriX")'; expect = "wire key 'uriX' != metaModel 'uri'"; code = 1 },
    @{ id = 'm3-constset-value'; file = 'src/lsp_types.c3'; from = 'FILE = 1,'; to = 'FILE = 9,'; expect = 'member FILE = 1 missing'; code = 1 },
    @{ id = 'm4-fake-since'; file = 'src/lsp_types.c3'; from = "struct NullValue`n{"; to = "struct NullValue @Since(`"9.9.9`")`n{"; expect = 'NullValue carries @Since'; code = 1 },
    @{ id = 'm5-doc-tag'; file = 'src/lsp_rpc.c3'; from = '<* Header name carrying the body length in bytes (not characters). *>'; to = '<summary>Header name</summary>'; expect = 'XML-style tag inside a C3 doc comment'; code = 1 },
    @{ id = 'm6-require-gone'; file = 'src/lsp_codec.c3'; from = '@require self.start_line <= 2147483647'; to = '@require true'; expect = 'numeric member has no @require'; code = 1 },
    @{ id = 'm7-method-arm'; file = 'src/lsp_types.c3'; from = 'case "textDocument/hover"'; to = 'case "textDocument/nope"'; expect = 'method table missing textDocument/hover'; code = 1 },
    @{ id = 'm8-read-id'; file = 'src/lsp_rpc.c3'; from = 'is_null()'; to = 'is_void()'; expect = 'read_id: is_null() missing'; code = 1 },
    @{ id = 'm9-union-guard'; file = 'src/lsp_codec.c3'; from = '@require self.kind != '; to = '@require true '; expect = 'integer union arm has no @require'; code = 1 }
)

foreach ($c in $cases) {
    $path = Join-Path $root $c.file
    $orig = Get-Content -Raw -LiteralPath $path
    if (-not $orig.Contains($c.from)) {
        Write-Output ("{0}: SKIP anchor not found in {1}" -f $c.id, $c.file)
        continue
    }
    $mutated = $orig.Replace($c.from, $c.to)
    Set-Content -NoNewline -LiteralPath $path -Value $mutated -Encoding utf8
    try {
        $out = & nu tools\audit.nu 2>&1 | Out-String
        $code = $LASTEXITCODE
        $hit = $out.Contains($c.expect)
        Write-Output ("{0}: exit={1} expected={2} caught={3}" -f $c.id, $code, $c.code, $hit)
        if (-not $hit) {
            Write-Output ($out.Substring(0, [Math]::Min(600, $out.Length)))
        }
    }
    finally {
        Set-Content -NoNewline -LiteralPath $path -Value $orig -Encoding utf8
    }
}
Write-Output '--- git status ---'
git status --porcelain

