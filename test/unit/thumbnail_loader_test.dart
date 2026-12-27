import 'dart:async';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';

import 'package:enpix/services/thumbnail/thumbnail_loader.dart';

void main() {
  test('clear discards in-flight results so they cannot repopulate cache',
      () async {
    final loader = ThumbnailLoader<String>();
    final gate = Completer<Uint8List?>();
    final first = loader.load('k', () => gate.future);

    loader.clear();
    gate.complete(Uint8List.fromList([1]));
    expect(await first, [1]);

    var fetches = 0;
    final second = await loader.load('k', () async {
      fetches++;
      return Uint8List.fromList([2]);
    });
    expect(second, [2]);
    expect(fetches, 1);
  });

  test('clear detaches older in-flight work from newer callers', () async {
    final loader = ThumbnailLoader<String>();
    final gate = Completer<Uint8List?>();
    final first = loader.load('k', () => gate.future);

    loader.clear();
    var fetches = 0;
    final second = await loader.load('k', () async {
      fetches++;
      return Uint8List.fromList([2]);
    });
    expect(second, [2]);
    expect(fetches, 1);

    gate.complete(Uint8List.fromList([1]));
    expect(await first, [1]);

    final third = await loader.load('k', () async {
      fetches++;
      return Uint8List.fromList([3]);
    });
    expect(third, [2]);
    expect(fetches, 1);
  });
}
