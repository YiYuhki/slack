import 'package:flutter/foundation.dart';
import 'package:material_ui/material_ui.dart';
import 'package:provider/provider.dart';

import '../api.dart';
import '../store.dart';
import '../widgets/common.dart';
import '../widgets/settings.dart';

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

enum _Step { signIn, register, verify, forgot, reset, google }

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
  final _code = TextEditingController();
  _Step _step = _Step.signIn;
  String _googleFlow = '';
  bool _busy = false;

  @override
  void dispose() {
    for (final c in [_server, _name, _email, _password, _code]) {
      c.dispose();
    }
    super.dispose();
  }

  void _go(_Step step) => setState(() {
    _step = step;
    _code.clear();
  });

  Future<void> _run(Future<void> Function(Store) action) async {
    if (_busy) return;
    setState(() => _busy = true);
    final s = context.read<Store>();
    await s.attempt(() async {
      if (!kIsWeb) await s.setServer(_server.text);
      await action(s);
    });
    if (mounted) setState(() => _busy = false);
  }

  Future<void> _submit() => _run((s) async {
    final email = _email.text, password = _password.text, code = _code.text.trim();
    switch (_step) {
      case _Step.signIn:
        if (!await s.login(email, password)) _go(_Step.verify);
      case _Step.register:
        if (!await s.register(_name.text, email, password)) _go(_Step.verify);
      case _Step.verify:
        await s.verify(email, code);
      case _Step.forgot:
        await s.forgotPassword(email);
        _password.clear();
        _go(_Step.reset);
      case _Step.reset:
        await s.resetPassword(email, code, password);
      case _Step.google:
        await s.finishGoogle(_googleFlow, code);
    }
  });

  Future<void> _google() => _run((s) async {
    final flow = await s.startGoogle();
    _googleFlow = flow.flowId;
    await openLink('${flow.url}');
    if (mounted) _go(_Step.google);
  });

  @override
  Widget build(BuildContext context) {
    final config = context.watch<Store>().config;
    final (subtitle, action) = switch (_step) {
      _Step.signIn => ('다시 만나 반갑습니다.', '로그인'),
      _Step.register => ('계정을 만들고 팀과 대화를 시작하세요.', '가입하기'),
      _Step.verify => ('${_email.text}(으)로 보낸 확인 코드를 입력하세요.', '확인'),
      _Step.forgot => ('가입한 이메일로 재설정 코드를 보내 드립니다.', '코드 받기'),
      _Step.reset => ('메일로 받은 코드와 새 비밀번호를 입력하세요.', '비밀번호 바꾸기'),
      _Step.google => ('브라우저에서 Google 로그인을 마친 뒤, 거기에 표시된 코드를 입력하세요.', '로그인'),
    };
    final entry = _step == _Step.signIn || _step == _Step.register;
    final withCode =
        _step == _Step.verify || _step == _Step.reset || _step == _Step.google;
    return _Card(
      title: '마루',
      subtitle: subtitle,
      children: [
        if (!kIsWeb && entry)
          Focus(
            // What the server offers decides which buttons are shown below.
            onFocusChange: (focused) {
              final s = context.read<Store>();
              if (!focused && parseServer(_server.text) != null) {
                s.attempt(() => s.setServer(_server.text));
              }
            },
            child: TextField(
              controller: _server,
              textInputAction: TextInputAction.next,
              keyboardType: TextInputType.url,
              autocorrect: false,
              decoration: const InputDecoration(
                labelText: '서버 주소',
                hintText: 'https://chat.example.com',
              ),
            ),
          ),
        if (_step == _Step.register)
          TextField(
            controller: _name,
            textInputAction: TextInputAction.next,
            autofillHints: const [AutofillHints.name],
            decoration: const InputDecoration(labelText: '이름'),
          ),
        if (entry || _step == _Step.forgot)
          TextField(
            controller: _email,
            textInputAction: TextInputAction.next,
            keyboardType: TextInputType.emailAddress,
            autofillHints: const [AutofillHints.email],
            decoration: const InputDecoration(labelText: '이메일'),
          ),
        if (withCode)
          TextField(
            controller: _code,
            autofocus: true,
            keyboardType: TextInputType.number,
            autofillHints: const [AutofillHints.oneTimeCode],
            onSubmitted: (_) => _submit(),
            decoration: const InputDecoration(labelText: '코드 (숫자 8자리)'),
          ),
        if (entry || _step == _Step.reset)
          TextField(
            controller: _password,
            obscureText: true,
            onSubmitted: (_) => _submit(),
            autofillHints: const [AutofillHints.password],
            decoration: InputDecoration(
              labelText: _step == _Step.reset ? '새 비밀번호' : '비밀번호',
              helperText: _step == _Step.signIn ? null : '8자 이상',
            ),
          ),
        FilledButton(onPressed: _busy ? null : _submit, child: Text(action)),
        if (entry && config.google)
          OutlinedButton(
            onPressed: _busy ? null : _google,
            child: const Text('Google로 계속하기'),
          ),
        if (_step == _Step.signIn && config.email)
          TextButton(
            onPressed: () => _go(_Step.forgot),
            child: const Text('비밀번호를 잊으셨나요?'),
          ),
        TextButton(
          onPressed: () => _go(_step == _Step.signIn ? _Step.register : _Step.signIn),
          child: Text(switch (_step) {
            _Step.signIn => '새 계정 만들기',
            _Step.register => '이미 계정이 있어요',
            _ => '로그인으로 돌아가기',
          }),
        ),
      ],
    );
  }
}

/// Signed in, but nothing could be loaded when the app started.
class OfflineScreen extends StatelessWidget {
  const OfflineScreen({super.key});

  @override
  Widget build(BuildContext context) {
    final s = context.read<Store>();
    return _Card(
      title: '마루',
      subtitle: '서버에 연결하지 못했습니다. 인터넷 연결을 확인하세요.',
      children: [
        FilledButton(onPressed: s.resume, child: const Text('다시 시도')),
        TextButton(onPressed: s.logout, child: const Text('로그아웃')),
      ],
    );
  }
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
      TextButton(onPressed: () => showDeleteAccount(context), child: const Text('계정 삭제')),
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
  bool _busy = false;

  @override
  void dispose() {
    _name.dispose();
    _code.dispose();
    super.dispose();
  }

  Future<void> _run(Future<void> Function(Store) action) async {
    if (_busy) return; // twice would make two
    _busy = true;
    final s = context.read<Store>();
    final ok = await s.attempt(() => action(s));
    _busy = false;
    if (ok) widget.onDone?.call();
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
