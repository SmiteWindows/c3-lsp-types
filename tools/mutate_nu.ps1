# Re-runs the audit mutations against tools/audit.nu and checks each is caught.
# Each case: file to touch, literal to replace, literal to put in, substring the audit
# is expected to print, and the exit code it must return.
#
# These are the drift classes the gate exists for: a renamed wire key, a changed
# constant, a version that nobody declared, a contract that went missing, a check that
# stopped running. The messages are the native ones, so they differ from the ones the
# Python audit prints.
#
# -Py runs the same cases against tools/audit.py and checks only the verdict (nonzero
# exit and a "problems: N" count), because the two tools do not share wording. Both
# sides have to catch every case: a gate that one of them misses is a gate that half
# the pipeline does not have.
param([switch]$Py)
$ErrorActionPreference = 'Stop'
$root = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
Set-Location $root

$cases = @(
    @{ id = 'm1-wire-key'; file = 'src/lsp_types.c3'; from = 'DocumentUri uri @Json("uri")'; to = 'DocumentUri uri @Json("uriX")'; expect = 'wire key uriX != metaModel uri'; code = 1 },
    @{ id = 'm2-constset-value'; file = 'src/lsp_types.c3'; from = 'FILE = 1,'; to = 'FILE = 9,'; expect = 'SymbolKind.File: 9 != metaModel 1'; code = 1 },
    @{ id = 'm3-string-enum'; file = 'src/lsp_types.c3'; from = 'const String SEMANTIC_TOKEN_TYPES_CLASS = "class";'; to = 'const String SEMANTIC_TOKEN_TYPES_CLASS = "klass";'; expect = 'SemanticTokenTypes: constants missing class'; code = 1 },
    @{ id = 'm4-fake-since'; file = 'src/lsp_types.c3'; from = "struct NullValue`n{"; to = "struct NullValue @Since(`"9.9.9`")`n{"; expect = 'NullValue carries @Since'; code = 1 },
    @{ id = 'm5-prose-since'; file = 'src/lsp_types.c3'; from = "`t// Since 3.16.0"; to = "`t// Since 9.9.9"; expect = ': no ''// Since 3.16.0'' prose line'; code = 1 },
    @{ id = 'm6-membership'; file = 'src/lsp_types.c3'; from = 'return v == 1 || v == 2;'; to = 'return v == 1 || v == 3;'; expect = 'InlayHintKind: membership test 1,3 != declared 1,2'; code = 1 },
    @{ id = 'm7-missing-decl'; file = 'src/lsp_types.c3'; from = "struct Location`n{"; to = "struct LocationX`n{"; expect = 'Location: metaModel wants a struct, found nothing'; code = 1 },
    @{ id = 'm8-require-gone'; file = 'src/lsp_codec.c3'; from = '@require self.start_line <= 2147483647'; to = '@require true'; expect = 'numeric member has no @require'; code = 1 },
    @{ id = 'm9-union-guard'; file = 'src/lsp_codec.c3'; from = '@require self.kind != '; to = '@require true '; expect = 'integer union arm has no'; code = 1 },
    @{ id = 'm10-doc-tag'; file = 'src/lsp_rpc.c3'; from = '<* Header name carrying the body length in bytes (not characters). *>'; to = '<summary>Header name</summary>'; expect = 'XML-style tag inside a C3 doc comment'; code = 1 },
    @{ id = 'm11-method-arm'; file = 'src/lsp_types.c3'; from = 'case "textDocument/hover"'; to = 'case "textDocument/nope"'; expect = 'method table missing textDocument/hover'; code = 1 },
    @{ id = 'm12-read-id'; file = 'src/lsp_rpc.c3'; from = 'is_null()'; to = 'is_void()'; expect = 'read_id: is_null() missing'; code = 1 }
)

$caught = 0
foreach ($c in $cases) {
    $path = Join-Path $root $c.file
    $orig = Get-Content -Raw -LiteralPath $path
    if (-not $orig.Contains($c.from)) {
        Write-Output ("{0}: SKIP anchor not found in {1}" -f $c.id, $c.file)
        continue
    }
    Set-Content -NoNewline -LiteralPath $path -Value $orig.Replace($c.from, $c.to) -Encoding utf8
    try {
        if ($Py) {
            $out = & python tools\audit.py 2>&1 | Out-String
            $code = $LASTEXITCODE
            $hit = ($code -eq $c.code) -and ($out -match 'problems: [1-9]')
        }
        else {
            $out = & nu tools\audit.nu 2>&1 | Out-String
            $code = $LASTEXITCODE
            $hit = $out.Contains($c.expect)
        }
        if ($hit -and ($code -eq $c.code)) { $caught += 1 }
        Write-Output ("{0}: exit={1} expected={2} caught={3}" -f $c.id, $code, $c.code, $hit)
        if (-not $hit) {
            Write-Output ($out.Substring(0, [Math]::Min(600, $out.Length)))
        }
    }
    finally {
        Set-Content -NoNewline -LiteralPath $path -Value $orig -Encoding utf8
    }
}
Write-Output ("--- caught {0} / {1}" -f $caught, $cases.Count)
git status --porcelain

