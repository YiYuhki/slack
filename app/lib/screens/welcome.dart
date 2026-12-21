import 'package:flutter/foundation.dart';
import 'package:material_ui/material_ui.dart';
import 'package:provider/provider.dart';

import '../api.dart';
import '../store.dart';

class _Card extends StatelessWidget {
  const _Card({required this.title, required this.subtitle, required this.children});
  final String title, subtitle;
  final List<Widget> children;

  @override
  Widget build(BuildContext context) {
    final t = Theme.of(context);
    return Scaffold(
      backgroundColor: t.colorScheme.surfaceContainerLow,
      body: Center(
        child: SingleChildScrollView(
          padding: const EdgeInsets.all(24),
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 380),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              spacing: 14,
              children: [
                Text(
                  title,
                  style: t.textTheme.headlineMedium?.copyWith(
                    fontWeight: FontWeight.w800,
                    color: t.colorScheme.primary,
                  ),
                ),
                Text(subtitle, style: t.textTheme.bodyLarge),
                const SizedBox(height: 4),
                ...children,
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class SignInScreen extends StatefulWidget {
  const SignInScreen({super.key});

  @override
  State<SignInScreen> createState() => _SignInScreenState();
}

class _SignInScreenState extends State<SignInScreen> {
  final _server = TextEditingController(text: apiBase);
  final _name = TextEditingController();
  final _email = TextEditingController();
  final _password = TextEditingController();
  bool _registering = false, _busy = false;

  @override
  void dispose() {
    _server.dispose();
    _name.dispose();
    _email.dispose();
    _password.dispose();
    super.dispose();
  }

  Future<void> _submit() async {
    if (_busy) return;
    setState(() => _busy = true);
    final s = context.read<Store>();
    await s.attempt(() async {
      if (!kIsWeb) await s.setServer(_server.text);
      await (_registering
          ? s.register(_name.text, _email.text, _password.text)
          : s.login(_email.text, _password.text));
    });
    if (mounted) setState(() => _busy = false);
  }

  @override
  Widget build(BuildContext context) => _Card(
    title: '마루',
    subtitle: _registering ? '계정을 만들고 팀과 대화를 시작하세요.' : '다시 만나 반갑습니다.',
    children: [
      if (!kIsWeb)
        TextField(
          controller: _server,
          textInputAction: TextInputAction.next,
          keyboardType: TextInputType.url,
          autocorrect: false,
          decoration: const InputDecoration(
            labelText: '서버 주소',
            hintText: 'https://chat.example.com',
          ),
        ),
      if (_registering)
        TextField(
          controller: _name,
          textInputAction: TextInputAction.next,
          autofillHints: const [AutofillHints.name],
          decoration: const InputDecoration(labelText: '이름'),
        ),
      TextField(
        controller: _email,
        textInputAction: TextInputAction.next,
        keyboardType: TextInputType.emailAddress,
        autofillHints: const [AutofillHints.email],
        decoration: const InputDecoration(labelText: '이메일'),
      ),
      TextField(
        controller: _password,
        obscureText: true,
        onSubmitted: (_) => _submit(),
        autofillHints: const [AutofillHints.password],
        decoration: InputDecoration(
          labelText: '비밀번호',
          helperText: _registering ? '8자 이상' : null,
        ),
      ),
      FilledButton(
        onPressed: _busy ? null : _submit,
        child: Text(_registering ? '가입하기' : '로그인'),
      ),
      TextButton(
        onPressed: () => setState(() => _registering = !_registering),
        child: Text(_registering ? '이미 계정이 있어요' : '새 계정 만들기'),
      ),
    ],
  );
}

class WorkspaceSetupScreen extends StatelessWidget {
  const WorkspaceSetupScreen({super.key});

  @override
  Widget build(BuildContext context) => _Card(
    title: '워크스페이스',
    subtitle: '새 워크스페이스를 만들거나, 받은 초대 코드로 참여하세요.',
    children: [
      const WorkspaceForms(),
      TextButton(onPressed: context.read<Store>().logout, child: const Text('로그아웃')),
    ],
  );
}

class WorkspaceForms extends StatefulWidget {
  const WorkspaceForms({super.key, this.onDone});
  final VoidCallback? onDone;

  @override
  State<WorkspaceForms> createState() => _WorkspaceFormsState();
}

class _WorkspaceFormsState extends State<WorkspaceForms> {
  final _name = TextEditingController();
  final _code = TextEditingController();

  @override
  void dispose() {
    _name.dispose();
    _code.dispose();
    super.dispose();
  }

  Future<void> _run(Future<void> Function(Store) action) async {
    final s = context.read<Store>();
    if (await s.attempt(() => action(s))) widget.onDone?.call();
  }

  @override
  Widget build(BuildContext context) => Column(
    mainAxisSize: MainAxisSize.min,
    crossAxisAlignment: CrossAxisAlignment.stretch,
    spacing: 12,
    children: [
      TextField(
        controller: _name,
        decoration: const InputDecoration(labelText: '새 워크스페이스 이름'),
        onSubmitted: (_) => _run((s) => s.createWorkspace(_name.text)),
      ),
      FilledButton(
        onPressed: () => _run((s) => s.createWorkspace(_name.text)),
        child: const Text('만들기'),
      ),
      const Divider(height: 24),
      TextField(
        controller: _code,
        decoration: const InputDecoration(labelText: '초대 코드'),
        onSubmitted: (_) => _run((s) => s.joinWorkspace(_code.text)),
      ),
      OutlinedButton(
        onPressed: () => _run((s) => s.joinWorkspace(_code.text)),
        child: const Text('참여하기'),
      ),
    ],
  );
}
