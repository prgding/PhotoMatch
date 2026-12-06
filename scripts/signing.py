#!/usr/bin/env python3
"""Sign and verify the application's stable macOS development identity."""

import argparse
import re
import subprocess

BUNDLE_ID = "local.photomatch.finder"
TEAM = "89TZ36T2GT"
REQUIREMENT = (
    f'identifier "{BUNDLE_ID}" and anchor apple generic '
    'and certificate 1[field.1.2.840.113635.100.6.2.1] exists '
    'and certificate leaf[field.1.2.840.113635.100.6.1.2] exists '
    f'and certificate leaf[subject.OU] = "{TEAM}"'
)


def run(*args, input_text=None):
    return subprocess.run(args, check=True, input=input_text, capture_output=True, text=True)


def select_identity():
    listing = run('/usr/bin/security', 'find-identity', '-v', '-p', 'codesigning').stdout
    candidates = set(re.findall(r'^\s*\d+\) ([A-F0-9]{40}) "Apple Development: [^"\n]+"',
                                listing, re.MULTILINE))
    if candidates:
        certificates = run('/usr/bin/security', 'find-certificate', '-a', '-p',
                           '-c', 'Apple Development').stdout
        for certificate in re.findall(r'-----BEGIN CERTIFICATE-----.*?-----END CERTIFICATE-----',
                                      certificates, re.DOTALL):
            details = run('/usr/bin/openssl', 'x509', '-noout', '-sha1', '-fingerprint',
                          '-subject', '-nameopt', 'RFC2253', input_text=certificate).stdout
            fingerprint = re.search(r'Fingerprint=([A-Fa-f0-9:]+)', details)
            subject = next((line for line in details.splitlines() if line.startswith('subject=')), '')
            if fingerprint and re.search(r'(?:^|,)OU=' + TEAM + r'(?:,|$)', subject):
                identity = fingerprint[1].replace(':', '').upper()
                if identity in candidates:
                    return identity
    raise RuntimeError(f'需要团队 {TEAM} 的有效 Apple Development 签名身份。')


def verify(bundle):
    run('/usr/bin/codesign', '--verify', '--deep', '--strict', '-R=' + REQUIREMENT, bundle)
    output = run('/usr/bin/codesign', '--display', '--requirements', '-', bundle)
    for line in (output.stdout + '\n' + output.stderr).splitlines():
        if line.startswith('designated => '):
            actual = line[len('designated => '):].replace('/* exists */', 'exists')
            if ' '.join(actual.split()) == REQUIREMENT:
                return
    raise RuntimeError('应用的 designated requirement 与项目的签名身份规则不一致。')


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    commands = parser.add_subparsers(dest='command', required=True)
    commands.add_parser('identity')
    sign = commands.add_parser('sign')
    sign.add_argument('bundle')
    sign.add_argument('identity')
    verify_command = commands.add_parser('verify')
    verify_command.add_argument('bundle')
    args = parser.parse_args()
    try:
        if args.command == 'identity':
            print(select_identity())
            return
        if args.command == 'sign':
            if not re.fullmatch(r'[A-F0-9]{40}', args.identity):
                raise RuntimeError('签名需要有效的开发者证书。')
            run('/usr/bin/codesign', '--force', '--sign', args.identity, '--timestamp=none',
                '--identifier', BUNDLE_ID, '--requirements', '=designated => ' + REQUIREMENT,
                args.bundle)
        verify(args.bundle)
    except subprocess.CalledProcessError as error:
        parser.exit(1, f'签名检查失败：{error.stderr or error.stdout or error}\n')
    except RuntimeError as error:
        parser.exit(1, f'{error}\n')


if __name__ == '__main__':
    main()
