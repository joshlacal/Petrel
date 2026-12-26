# Releasing Petrel for Kotlin to Maven Central

The SDK publishes as `blue.catbird:petrel-kotlin`. A release is a signed bundle uploaded to the Maven Central Publisher Portal, validated there, and then published by a maintainer in the Portal. The upload never publishes by itself. [Portal upload guide](https://central.sonatype.org/publish/publish-portal-upload/) · [Publishing requirements](https://central.sonatype.org/publish/requirements/)

## One-time setup

1. Create an account at [central.sonatype.com](https://central.sonatype.com) and register the namespace `blue.catbird`. The Portal assigns a verification key. Add it as a DNS TXT record on `catbird.blue`, confirm it with `dig -t txt catbird.blue`, then request verification. [Namespace registration](https://central.sonatype.org/register/namespace/)
2. Create a PGP key for signing and send its public half to `keyserver.ubuntu.com` or `keys.openpgp.org`. Central validates signatures made by the primary key, so sign with the primary key and not a signing subkey. [PGP requirements](https://central.sonatype.org/publish/requirements/gpg/)
3. Generate a user token in the Portal.
4. In the GitHub repository, create an environment named `maven-central` with required reviewers, and add these environment secrets:

| Secret | Value |
| --- | --- |
| `MAVEN_SIGNING_KEY` | ASCII-armored private key (`gpg --armor --export-secret-keys <KEYID>`) |
| `MAVEN_SIGNING_PASSWORD` | Passphrase of that key |
| `MAVEN_CENTRAL_TOKEN_USERNAME` | User token username |
| `MAVEN_CENTRAL_TOKEN_PASSWORD` | User token password |

## Each release

1. Set `petrelVersion` in `kotlin/gradle.properties` to the version to release and land that change on `main`. It is the version local and composite builds use when no `-Pversion` is given, and the release workflow refuses a requested version that differs from it.
1. Run the **Kotlin release** workflow from `main` with the version to release. It runs the tests, stages the signed bundle and uploads it with `publishingType=USER_MANAGED`. The job ends when the Portal reports `VALIDATED` and fails when it reports `FAILED`.
2. Open [Deployments](https://central.sonatype.com/publishing/deployments), review the validated deployment and press **Publish**. A published version cannot be changed or removed. Press **Drop** instead to discard it.
3. After the Portal reports `PUBLISHED`, confirm a clean consumer resolves `implementation("blue.catbird:petrel-kotlin:<version>")` from `mavenCentral()`.

## Running it locally

Check the layout without a signing key or an upload from the repository root.

```sh
cd kotlin
python3 scripts/central-bundle.py stage --allow-unsigned
```

For a signed bundle, supply the four environment variables from the one-time setup
through your secret manager. From the same `kotlin/` directory, stage the version
declared in `gradle.properties`.

```sh
version="$(sed -n 's/^petrelVersion=//p' gradle.properties | tr -d '[:space:]')"
ORG_GRADLE_PROJECT_signingKey="$MAVEN_SIGNING_KEY" \
ORG_GRADLE_PROJECT_signingPassword="$MAVEN_SIGNING_PASSWORD" \
  python3 scripts/central-bundle.py stage --version "$version"
```

To send that signed bundle to the Portal for validation, run the upload separately.

```sh
CENTRAL_TOKEN_USERNAME="$MAVEN_CENTRAL_TOKEN_USERNAME" \
CENTRAL_TOKEN_PASSWORD="$MAVEN_CENTRAL_TOKEN_PASSWORD" \
  python3 scripts/central-bundle.py upload "build/central-bundle-${version}.zip"
```

`stage` checks what Central validates before anything leaves the machine: a release version, the required POM fields, the binary, sources and API reference archives, MD5 and SHA-1 checksums that match their files, and an armored signature for every file. `upload` refuses a bundle that is missing signatures.

## Android consumers

The published artifact is a JVM library. Android applications add it as a normal dependency. See the SDK guide for platform-specific runtime dependencies. [Kotlin guide](README.md)
