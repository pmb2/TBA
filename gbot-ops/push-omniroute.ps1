# Push the local OmniRoute branch to the pmb2 fork.
# The persistent GITHUB_TOKEN PAT cannot write repository contents, but the gh
# OAuth keyring token can. This wrapper uses the OAuth token for one push only.
param(
  [string]$Remote = 'fork',
  [string]$Branch = 'local/main-v3.8.54'
)
$ErrorActionPreference = 'Stop'

$status = gh auth status --show-token 2>&1 | Out-String
$oauth = [regex]::Match($status, 'gho_[A-Za-z0-9_]+').Value
if (-not $oauth) { throw 'No gh OAuth token found; run gh auth login first.' }

$previous = $env:GITHUB_TOKEN
try {
  $env:GITHUB_TOKEN = $oauth
  git -C 'C:\Users\TBA\OmniRoute' push $Remote "HEAD:$Branch"
} finally {
  if ($previous) { $env:GITHUB_TOKEN = $previous }
  else { Remove-Item Env:GITHUB_TOKEN -ErrorAction SilentlyContinue }
}
