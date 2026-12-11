// GeneratedImage.toPng on the web (stored-block zlib), decoded by the
// browser itself: dart2js and dart2wasm.
@TestOn('browser')
library;

import 'dart:js_interop';
import 'dart:typed_data';

import 'package:flutter_edge_ai/engine.dart';
import 'package:flutter_test/flutter_test.dart';

@JS('eval')
external JSAny? _eval(JSString source);

@JS('__pngTest.decode')
external JSPromise<JSUint8ClampedArray> _decode(JSUint8Array png);

void main() {
  setUpAll(() {
    _eval(
      '''
      window.__pngTest = {
        decode: async (bytes) => {
          const bitmap = await createImageBitmap(
            new Blob([bytes], {type: 'image/png'}),
            {premultiplyAlpha: 'none', colorSpaceConversion: 'none'});
          const canvas = new OffscreenCanvas(bitmap.width, bitmap.height);
          const context = canvas.getContext('2d');
          context.drawImage(bitmap, 0, 0);
          return context.getImageData(0, 0, bitmap.width, bitmap.height).data;
        },
      };
    '''
          .toJS,
    );
  });

  for (final format in ImagePixelFormat.values) {
    test(
      'the browser decodes the PNG to its pixels (${format.name})',
      () async {
        const width = 7, height = 5;
        final channels = format.bytesPerPixel;
        final pixels = Uint8List.fromList([
          for (var i = 0; i < width * height * channels; i++)
            // Opaque alpha: the browser's decode keeps the colours exactly.
            channels == 4 && i % 4 == 3 ? 255 : (i * 37) & 0xFF,
        ]);
        final image = GeneratedImage(
          width: width,
          height: height,
          format: format,
          pixels: pixels,
          seed: 0,
          elapsed: Duration.zero,
          backend: PreferredBackend.gpu,
        );

        final rgba = (await _decode(image.toPng().toJS).toDart).toDart;

        expect(rgba.length, width * height * 4);
        for (var p = 0; p < width * height; p++) {
          for (var c = 0; c < 3; c++) {
            expect(
              rgba[p * 4 + c],
              pixels[p * channels + c],
              reason: 'pixel $p',
            );
          }
        }
      },
    );
  }
}
