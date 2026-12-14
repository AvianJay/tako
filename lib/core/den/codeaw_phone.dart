import 'dart:convert';

import '../../data/audit_repository.dart';
import '../../platform/capabilities.dart';
import '../automation/automation_capability.dart';
import '../chat/content_block.dart';
import '../permissions/permission_gate.dart';
import '../providers/cancel_token.dart';
import '../tools/tool.dart';
import '../tools/tool_executor.dart';
import '../tools/tool_registry.dart';
import '../util/json.dart';
import 'den_client.dart';

/// A restricted foreground executor. No remote caller controls a tool name,
/// file path, Shortcut input, allowlist, conversation or permission policy.
final class CodeawPhone {
  CodeawPhone({
    required this.tools,
    required this.policy,
    required this.audit,
    required this.automation,
    required this.names,
    required this.available,
  });
  final ToolRegistry Function() tools;
  final PermissionPolicy Function() policy;
  final AuditRepository audit;
  final AutomationCapability automation;
  final List<String> Function() names;
  final bool Function() available;
  static String _name(String kind) =>
      kind == 'shortcut' ? 'run_shortcut' : 'connected_$kind';

  List<String> get shortcuts =>
      !available() ||
          tools().get('run_shortcut') == null ||
          policy().overrides['run_shortcut'] == ToolPermission.deny
      ? []
      : names()
            .where((name) => name.isNotEmpty && name.length <= 200)
            .take(16)
            .toList();
  List<String> get actions => !available()
      ? []
      : [
          for (final kind in [
            'question',
            'attachment',
            if (automation.isAvailable) 'notify',
            if (shortcuts.isNotEmpty) 'shortcut',
          ])
            if (policy().overrides[_name(kind)] != ToolPermission.deny) kind,
        ];

  /// Every approval is a real, single-use foreground decision. The host
  /// passes only the value actually entered/previewed at that decision.
  Future<String> perform(
    CapabilityRequest request,
    Future<JsonMap?> Function() review,
  ) async {
    final kind = request.kind;
    final name = _name(kind);
    final shortcut = kind == 'shortcut' ? tools().get(name) : null;
    bool valid() =>
        available() &&
        !request.expired &&
        actions.contains(kind) &&
        (kind != 'shortcut' ||
            (shortcut != null &&
                tools().get(name) == shortcut &&
                shortcuts.contains(request.prompt)));
    if (!valid()) throw const FormatException('Disabled on phone');
    JsonMap? response;
    var leased = false;
    late final PermissionGate gate;
    gate = PermissionGate(
      loadPolicy: () async {
        final current = policy();
        return current.copyWith(
          fullPermissions: false,
          skipHighRiskConfirmations: false,
          overrides: {
            ...current.overrides,
            name: current.overrides[name] == ToolPermission.deny
                ? ToolPermission.deny
                : ToolPermission.ask,
          },
        );
      },
    );
    gate.onWaiting = (p) async {
      if (p.toolName == name && valid()) response = await review();
      gate.decide(
        response != null && valid()
            ? PermissionChoice.allowOnce
            : PermissionChoice.deny,
      );
    };
    final binding = _PhoneOperation(name, valid, () async {
      if (!valid()) throw const FormatException('Unavailable');
      if (kind == 'notify') {
        if (!await automation.requestNotifications() || !valid()) {
          throw const FormatException('Permission unavailable');
        }
        await automation.notify(
          'connected:${request.key}',
          'Codeaw',
          request.prompt,
        );
        response = {'status': 'submitted_to_os'};
      }
    });
    final registry = ToolRegistry([shortcut ?? binding]);
    final runtime = ToolExecutor(
      registry: registry,
      permissions: gate,
      audit: audit,
      onStarted: (call, ctx) async {
        if (!valid() || response == null) {
          throw const FormatException('Inactive');
        }
        await request.decide(true);
        leased = true;
        if (!valid()) throw const FormatException('Inactive');
      },
    );
    final result = await runtime.execute(
      ToolCallBlock(
        id: request.key,
        name: name,
        arguments: jsonEncode(
          kind == 'shortcut'
              ? {'name': request.prompt}
              : {'request': request.key},
        ),
      ),
      ToolContext(
        conversationId: 'connected:${request.key}',
        messageId: request.key,
        cancel: CancelToken(),
      ),
    );
    if (!leased) {
      if (response == null && valid()) return request.decide(false);
      return 'unknown';
    }
    if (kind == 'shortcut') response = {'status': 'invoked'};
    if (result.result.isError) response = {'status': 'unknown'};
    await request.complete(response!);
    return result.result.isError ? 'unknown' : 'returned';
  }
}

/// Internal foreground-only bindings: do not advertise them to the local
/// model. The audit records only an opaque request reference, not a selected
/// file, question answer or notification text.
final class _PhoneOperation extends Tool implements Capability {
  _PhoneOperation(this.name, this._valid, this._run);
  @override
  final String name;
  final bool Function() _valid;
  final Future<void> Function() _run;
  @override
  bool get isAvailable => _valid();
  @override
  Capability get requires => this;
  @override
  String get description => 'Explicit one-time Connected response';
  @override
  JsonMap get schema => const {
    'type': 'object',
    'properties': {
      'request': {'type': 'string'},
    },
    'required': ['request'],
    'additionalProperties': false,
  };
  @override
  RiskLevel riskFor(JsonMap args, ToolContext ctx) => RiskLevel.high;
  @override
  Future<ToolResult> run(JsonMap args, ToolContext ctx) async {
    await _run();
    return const ToolResult(content: '{"status":"handled"}');
  }
}
