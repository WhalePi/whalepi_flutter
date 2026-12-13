import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../main.dart';
import '../services/app_settings.dart';

/// App preferences. Changes apply immediately and are remembered.
class SettingsScreen extends StatelessWidget {
  const SettingsScreen({super.key});

  @override
  Widget build(BuildContext context) {
    final settings = AppSettings.instance;
    return Scaffold(
      appBar: AppBar(title: const Text('> Settings')),
      body: ListenableBuilder(
        listenable: settings,
        builder: (context, _) => ListView(
          padding: const EdgeInsets.all(12),
          children: [
            _SettingCard(
              title: 'Summary poll interval',
              description:
                  'How often AUTO asks the WhalePi for a summary. '
                  'At most once per second.',
              child: _SecondsStepper(
                label: 'Summary poll interval',
                value: settings.pollSeconds,
                min: AppSettings.minPollSeconds,
                max: AppSettings.maxPollSeconds,
                defaultValue: AppSettings.defaultPollSeconds,
                onChanged: (v) => settings.pollSeconds = v,
              ),
            ),
            const SizedBox(height: 12),
            _SettingCard(
              title: 'GPS timeout',
              description:
                  'Seconds since the last good GPS fix before the GPS pane '
                  'shows a warning. PAMGuard may update GPS less often than '
                  'the app polls, so the last fix is kept until then.',
              child: _SecondsStepper(
                label: 'GPS timeout',
                value: settings.gpsTimeoutSeconds,
                min: AppSettings.minGpsTimeoutSeconds,
                max: AppSettings.maxGpsTimeoutSeconds,
                defaultValue: AppSettings.defaultGpsTimeoutSeconds,
                onChanged: (v) => settings.gpsTimeoutSeconds = v,
              ),
            ),
            const SizedBox(height: 12),
            _SettingCard(
              title: 'Summary pane order',
              description:
                  'Tap a pane on the Summary tab, then use the arrows in its '
                  'title bar to move it up or down.',
              child: Align(
                alignment: Alignment.centerLeft,
                child: OutlinedButton.icon(
                  onPressed:
                      listEquals(
                        settings.sectionOrder,
                        AppSettings.defaultSectionOrder,
                      )
                      ? null
                      : settings.resetSectionOrder,
                  icon: const Icon(Icons.restart_alt, size: 18),
                  label: const Text(
                    'Reset to default order',
                    style: TextStyle(fontFamily: 'monospace'),
                  ),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _SettingCard extends StatelessWidget {
  final String title;
  final String description;
  final Widget child;

  const _SettingCard({
    required this.title,
    required this.description,
    required this.child,
  });

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        border: Border.all(
          color: TerminalColors.primary.withValues(alpha: 0.4),
        ),
        color: TerminalColors.surface,
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            title,
            style: const TextStyle(
              fontFamily: 'monospace',
              fontWeight: FontWeight.bold,
              color: TerminalColors.primary,
            ),
          ),
          const SizedBox(height: 4),
          Text(
            description,
            style: const TextStyle(
              fontFamily: 'monospace',
              fontSize: 12,
              color: TerminalColors.textDim,
            ),
          ),
          const SizedBox(height: 12),
          child,
        ],
      ),
    );
  }
}

/// − value + control. Tapping the value lets the user type one in.
class _SecondsStepper extends StatelessWidget {
  final String label;
  final int value;
  final int min;
  final int max;
  final int defaultValue;
  final ValueChanged<int> onChanged;

  const _SecondsStepper({
    required this.label,
    required this.value,
    required this.min,
    required this.max,
    required this.defaultValue,
    required this.onChanged,
  });

  @override
  Widget build(BuildContext context) {
    // Wraps so the Default button drops below the stepper on narrow phones.
    return Wrap(
      crossAxisAlignment: WrapCrossAlignment.center,
      spacing: 8,
      children: [
        Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            IconButton(
              icon: const Icon(Icons.remove),
              tooltip: 'Decrease',
              onPressed: value > min ? () => onChanged(value - 1) : null,
            ),
            InkWell(
              onTap: () => _editValue(context),
              child: Container(
                width: 88,
                padding: const EdgeInsets.symmetric(vertical: 8),
                decoration: BoxDecoration(
                  border: Border.all(color: TerminalColors.grey),
                ),
                child: Text(
                  '$value s',
                  textAlign: TextAlign.center,
                  style: const TextStyle(
                    fontFamily: 'monospace',
                    fontSize: 16,
                    fontWeight: FontWeight.bold,
                    color: TerminalColors.text,
                  ),
                ),
              ),
            ),
            IconButton(
              icon: const Icon(Icons.add),
              tooltip: 'Increase',
              onPressed: value < max ? () => onChanged(value + 1) : null,
            ),
          ],
        ),
        TextButton(
          onPressed: value == defaultValue
              ? null
              : () => onChanged(defaultValue),
          child: Text(
            'Default (${defaultValue}s)',
            style: const TextStyle(fontFamily: 'monospace', fontSize: 12),
          ),
        ),
      ],
    );
  }

  Future<void> _editValue(BuildContext context) async {
    final controller = TextEditingController(text: '$value');
    final result = await showDialog<int>(
      context: context,
      builder: (context) {
        void submit() {
          final parsed = int.tryParse(controller.text.trim());
          if (parsed != null) Navigator.pop(context, parsed.clamp(min, max));
        }

        return AlertDialog(
          title: Text('> $label'),
          content: TextField(
            controller: controller,
            autofocus: true,
            keyboardType: TextInputType.number,
            inputFormatters: [FilteringTextInputFormatter.digitsOnly],
            decoration: InputDecoration(
              suffixText: 's',
              helperText: '$min – $max seconds',
            ),
            onSubmitted: (_) => submit(),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context),
              child: const Text('Cancel'),
            ),
            TextButton(onPressed: submit, child: const Text('OK')),
          ],
        );
      },
    );
    if (result != null) onChanged(result);
  }
}
