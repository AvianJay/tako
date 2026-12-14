import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../app/app_controller.dart';
import '../../core/den/codeaw.dart';
import '../../core/den/den_client.dart';
import 'shared_memory_page.dart';

class CodeawMemoryButton extends ConsumerWidget {
  const CodeawMemoryButton({
    super.key,
    required this.api,
    required this.device,
    required this.grantId,
  });
  final DenClient api;
  final CodeawDevice device;
  final String grantId;
  @override
  Widget build(BuildContext context, WidgetRef ref) => TextButton.icon(
    icon: const Icon(Icons.people_outline),
    label: const Text('共享記憶與偏好'),
    onPressed: () => Navigator.of(context).push<void>(
      MaterialPageRoute(
        builder: (_) => SharedMemoryPage(
          call: (method, params) =>
              api.sharedMemory(device.id, grantId, method, params),
          server: api.server.toString(),
          deviceId: device.id,
          grantId: grantId,
          side: 'tako',
          summaries: () async {
            if (!context.mounted) return [];
            final app = ref.read(appControllerProvider);
            if (!identical(app.den.codeaw, api)) return [];
            return [
              for (final entry in await app.memory.list())
                if (entry.text.trim().isNotEmpty) entry.text,
            ];
          },
        ),
      ),
    ),
  );
}
