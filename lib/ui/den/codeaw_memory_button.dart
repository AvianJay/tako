import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../app/app_controller.dart';
import '../../core/den/codeaw.dart';
import '../../core/den/den_client.dart';
import '../../core/den/shared_question.dart';
import 'memory_collections.dart';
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
          manageCollections: (ctx) async =>
              (await Navigator.of(ctx).push<bool>(
                MaterialPageRoute(
                  builder: (_) => MemoryCollections(
                    api: api,
                    device: device,
                    grantId: grantId,
                  ),
                ),
              )) ==
              true,
          prepareQuestion: (selection) async {
            final app = ref.read(appControllerProvider);
            final provider = app.selectedProvider;
            if (provider == null || !identical(app.den.codeaw, api)) {
              throw const FormatException();
            }
            final prepared = SharedContextQuestion(
              api: api,
              provider: provider,
              adapterFor: app.adapterFor,
              selection: selection,
            );
            return (
              destination: prepared.destination,
              send: (String question, bool Function() live) =>
                  prepared.send(question, () {
                    if (!live() ||
                        !context.mounted ||
                        !app.appInForeground ||
                        !identical(app.den.codeaw, api) ||
                        app.busy) {
                      return false;
                    }
                    final current = app.selectedProvider;
                    return current != null &&
                        current.id == provider.id &&
                        current.baseUrl == provider.baseUrl &&
                        current.model == provider.model &&
                        current.requestApiType == provider.requestApiType;
                  }),
            );
          },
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
