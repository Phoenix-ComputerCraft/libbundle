# Bundle Theory
This file contains various notes on the workings and system structure of bundles in a Phoenix desktop system.

## Structure
A bundle is a folder containing the following structure inside:
- `Bundle.ext/` - bundle folder
  - `info.toml` - information manifest
  - `bin/` - primary executable files
    - `Bundle.lua` - example main executable (may be named in `info.toml`), usually graphical
    - `alternate_command.lua` - another executable which is not opened on double-click but can be run through `open`, may be command-line or graphical
  - `lib/` - library files automatically available in `package.path`
    - `modules/` - recommended directory for plug-in/extension libraries; won't be integrated into the system on bundle thinning
      - `example.lua` - example plug-in file, loadable through `require "modules.example"`
    - `foo.lua` - example single library file
    - `bar.a` - example archive library
    - `baz/` - example unpacked library
      - `init.lua`
      - `bfg.lua`
  - `libexec/` - helper programs which may be called by the bundle, not intended to be launched directly, may run in the background
    - `Bundlemgr.lua` - background manager for the bundle
  - `share/` - resource files for the bundle (should be treated similar to `/usr/share/Bundle/` and not simply `/usr/share/`)
    - `Bundle.bimg` - primary icon set (may be named in `info.toml`)
    - `data.txt` - example text file
    - `levels.bin` - example binary file
    - `interface.xml` - example interface file
  - `signature.p7s` - code signature manifest for every file in the bundle

## `info.toml`
The `info.toml` file contains metadata for the bundle. See the schema for more information on the contents.

## Bundle thinning
A bundle may be thinned to reduce its size on disk. Bundle thinning involves removing any shared libraries that can be resolved to the system library store in `/usr/lib`, or possibly moving them into the store. System libraries and versions are identified in `info.toml`, and if the system has a matching version installed already, it is removed from the bundle during thinning. Libraries in `lib/modules` are not thinned, as this directory is reserved exclusively for bundle-specific libraries (and would also theoretically conflict with the kernel's module directory `/lib/modules`).

## Code signatures
Bundles can contain code signatures over the bundle's contents. The signature manifest, `signature.p7s`, is a PKCS#7/CMS `SignedData` structure containing a signed text file with the SHA-256 hashes of every file in the bundle (except `signature.p7s`), as well as the certificate of the bundle signer. The signature algorithm MUST be Ed25519, for compatibility with CCryptoLib. The file should be formatted as a series of lines containing the file hash in hex, at least one space (usually two), and the path to the file relative to the bundle. For example:

```
3f21d9a07b484f6107315b60d245c86a5d1f1d3e347cea5b98df9878c5002114  bin/myapp.lua
6bb9edccc7e8b95865f9969548084abe509295653d1423a4c0bb7b01fccb2bf3  info.toml
7454e5ddf70766fdd3532d4ab06b7dd21669de9e3a194094ce247be9bc266d30  lib/mylib.lua
755ef7f95a1fcad528da79bc7f8de732f335fead6babcf6117872c2a41ff2fa7  share/icon.bimg
```

The signature may be rejected if:
- the embedded certificate has no path to a trusted root (in `/etc/certs`)
- the signature does not match any signer
- the signature matches the signer but is invalid for the manifest
- any hash in the manifest does not match the file on disk

## Single file format
Bundles can be compressed into a ZIP file for transfer as a single file. This will inhibit actions like thinning, but it makes it easier to distribute the bundle without a full installer (which is the goal of bundles in the first place). For best results, an application bundle should prepend the string `#!/usr/bin/open -z<LF>` to the ZIP, shifting all offsets in the file to compensate for the extra data. This allows the bundle to be executed directly without needing to use the `open` command, while keeping the file recognizable as a well-formed ZIP file.

Implementing this requires a number of parts:
- `Bundle:exec` must be able to handle loading the binary from the ZIP instead of disk. (Will this require modifications to `exec`? Perhaps by passing in the initial function.)
- `Bundle:exec` must also insert a searcher in `package.searchers` which loads libraries from `lib` in the ZIP.
- `Bundle:openResource` must return a fake file handle into the `share` folder of the ZIP, instead of looking on disk.
- `Bundle:startHelper` must do the same things as `Bundle:exec` but for `libexec`.

## Standard locations
Applications are expected to live in `/usr/apps` or `~/apps`. Programs in there will appear in the application launcher, and will be queried for things like file type registrations. Regular Lua files may be placed there too, but they will lack any advanced features that bundles provide. Libraries may not be placed here - use a bundle for programs which require libraries.
