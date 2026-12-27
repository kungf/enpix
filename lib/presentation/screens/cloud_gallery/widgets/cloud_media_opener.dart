import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'package:enpix/core/theme/context_ext.dart';
import 'package:enpix/presentation/screens/cloud_gallery/widgets/cloud_image_viewer.dart';
import 'package:enpix/presentation/shared/widgets/enpix_progress.dart';
import 'package:enpix/services/cloud/cloud_media.dart';
import 'package:enpix/services/cloud/cloud_providers.dart';
import 'package:enpix/services/providers.dart';

/// Downloads, decrypts and opens a cloud photo in the full-screen viewer.
Future<void> openCloudMediaViewer({
  required BuildContext context,
  required WidgetRef ref,
  required CloudMedia media,
}) async {
  final messenger = ScaffoldMessenger.of(context);
  final red = context.colors.brandRed;
  if (!ref.read(credentialServiceProvider).hasMasterKey) {
    messenger.showSnackBar(
      const SnackBar(content: Text('请先在设置中设置加密密码')),
    );
    return;
  }

  final navigator = Navigator.of(context, rootNavigator: true);
  var dialogOpen = true;
  unawaited(
    showDialog<void>(
      context: context,
      barrierDismissible: false,
      builder: (_) => const PopScope(
        canPop: false,
        child: Center(child: EnpixCircularProgress()),
      ),
    ),
  );

  void closeDialog() {
    if (!dialogOpen) return;
    dialogOpen = false;
    if (navigator.mounted) navigator.pop();
  }

  try {
    final content =
        await ref.read(cloudMediaRepositoryProvider).fetchOriginal(media);
    closeDialog();
    if (!context.mounted) return;
    await navigator.push(
      MaterialPageRoute<void>(
        builder: (_) => CloudImageViewer(data: content.bytes),
      ),
    );
  } on Exception catch (e) {
    closeDialog();
    if (context.mounted && messenger.mounted) {
      messenger.showSnackBar(
        SnackBar(content: Text('打开失败: $e'), backgroundColor: red),
      );
    }
  }
}
