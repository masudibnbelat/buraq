import 'package:flutter/material.dart';
import '../models/models.dart';
import '../services/api_client.dart';
import '../widgets/common.dart';
import '../widgets/responsive.dart';
import 'chat_screen.dart';

/// Username search ONLY. Typing a username queries the live API
/// `GET /users/:username/exists`. Found → tap to open that user's
/// chat (first message is a friend request). Not found → plain text.
/// No demo results, no other search kinds.
class SearchScreen extends StatefulWidget {
  const SearchScreen({super.key});

  @override
  State<SearchScreen> createState() => _SearchScreenState();
}

class _SearchScreenState extends State<SearchScreen> {
  final _ctrl = TextEditingController();
  bool? _exists;
  bool _busy = false;
  String? _error;

  @override
  void dispose() {
    _ctrl.dispose();
    super.dispose();
  }

  Future<void> _check() async {
    final q = _ctrl.text.trim().toLowerCase();
    final uErr = validateUsername(q);
    setState(() {
      _exists = null;
      _error = uErr;
      _busy = uErr == null;
    });
    if (uErr != null) return;
    try {
      final exists = await ApiClient().userExists(q);
      if (mounted) setState(() => _exists = exists);
    } on ApiException catch (e) {
      if (mounted) setState(() => _error = e.message);
    } catch (_) {
      if (mounted) setState(() => _error = 'Could not reach the server.');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  void _openChat(String username) {
    final chat = ChatItem(
      id: 'live-$username',
      name: username,
      username: username,
      lastMessage: '',
      time: DateTime.now(),
      avatarColor: Colors.teal,
    );
    Navigator.push(context, MaterialPageRoute(builder: (_) => ChatScreen(chat: chat)));
  }

  @override
  Widget build(BuildContext context) {
    final q = _ctrl.text.trim().toLowerCase();
    return Scaffold(
      appBar: AppBar(title: const Text('Search')),
      body: ResponsiveCenter(
        maxWidth: 600,
        child: ListView(
          padding: const EdgeInsets.symmetric(vertical: 16),
          children: [
            TextField(
              controller: _ctrl,
              autofocus: true,
              onChanged: (_) => setState(() {
                _exists = null;
                _error = null;
              }),
              onSubmitted: (_) => _check(),
              decoration: const InputDecoration(
                prefixIcon: Icon(Icons.search),
                hintText: 'Username',
                prefixText: '@',
              ),
            ),
            const SizedBox(height: 12),
            FilledButton(
              onPressed: _busy ? null : _check,
              child: _busy
                  ? const SizedBox(
                      width: 20, height: 20, child: CircularProgressIndicator(strokeWidth: 2))
                  : const Text('Search'),
            ),
            if (_error != null) ...[
              const SizedBox(height: 12),
              Text(_error!, style: TextStyle(color: Theme.of(context).colorScheme.error)),
            ],
            if (_exists == true) ...[
              const SizedBox(height: 12),
              Card(
                child: ListTile(
                  leading: UserAvatar(name: q, color: Colors.teal),
                  title: Text('@$q'),
                  trailing: FilledButton(
                    onPressed: () => _openChat(q),
                    child: const Text('Message'),
                  ),
                ),
              ),
            ] else if (_exists == false) ...[
              const SizedBox(height: 12),
              const Card(child: ListTile(title: Text('No user with this username'))),
            ],
          ],
        ),
      ),
    );
  }
}
