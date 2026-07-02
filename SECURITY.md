# Security Policy

## Supported Version

Security fixes are made against the latest version on the default branch. Older builds are not supported.

## Reporting a Vulnerability

Use GitHub's private vulnerability reporting for this repository. Do not post channel secrets, Supabase credentials, device credentials, clipboard contents, or an unpatched exploit in a public issue.

Include the affected version, reproduction steps, impact, and any suggested mitigation. Please allow reasonable time for investigation and a coordinated fix before public disclosure.

## Security Boundary

ClipSync personal v1 is accountless and intended for one person or a small trusted group using a dedicated Supabase project. The publishable key does not provide row-level confidentiality: a party holding the project URL and key can enumerate encrypted rows and visible metadata and may use operations allowed by the Storage policies. Clipboard payloads are protected by the separate channel secret.

Local clipboard history is stored unencrypted in SwiftData. Protect the Mac account and disk, and do not retain secrets in ClipSync when this local-storage model is unacceptable.

