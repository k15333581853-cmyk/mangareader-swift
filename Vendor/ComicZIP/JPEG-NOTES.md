# ReaderJPEG

This software is based in part on the work of the Independent JPEG Group.

The decoder in Sources/ReaderJPEG/src is a subset of [libjpeg-turbo 3.2.1](https://github.com/libjpeg-turbo/libjpeg-turbo/releases/tag/3.2.1).
The source archive libjpeg-turbo-3.2.1.tar.gz has SHA-256
`c27ad72a68da151177929aa969ae773a2da5ac2af9ce946079314fdac8cece7f`.

See [JPEG-LICENSE.md](JPEG-LICENSE.md) and [JPEG-README.ijg](JPEG-README.ijg).
The 64-bit configuration headers and precision wrappers use the upstream CMake build with
`-DWITH_SIMD=0 -DENABLE_SHARED=OFF -DWITH_TURBOJPEG=OFF`. Only the decode translation
units listed in Package.swift and their include dependencies are bundled. Trailing whitespace was normalized. ReaderJPEG.c
and include/ReaderJPEG.h implement the app's bounded scanline API separately.
