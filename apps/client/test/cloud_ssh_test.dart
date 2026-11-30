import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:aterm_client/api/api_client.dart';
import 'package:aterm_client/ssh/cloud_ssh.dart';
import 'package:flutter_test/flutter_test.dart';

const _ticket = 'AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA';
Map<String, dynamic> _window(String id) => {
  'session_id': id,
  'host_id': 'host',
  'host_name': 'Server',
  'window_name': 'Window $id',
  'state': 'running',
  'attached_devices': 1,
};

class _Server {
  _Server(this.server) {
    server.listen((request) async {
      requests.add('${request.method} ${request.uri.path}');
      if (WebSocketTransformer.isUpgradeRequest(request)) {
        final socket = await WebSocketTransformer.upgrade(request);
        sockets.add(socket);
        socket.listen((dynamic data) {
          if (data == _ticket) {
            tickets.add(data as String);
            socket.add(
              jsonEncode({
                'type': 'snapshot',
                'sequence': 4,
                'columns': 80,
                'rows': 24,
                'data': base64Encode(utf8.encode('snapshot\r\n')),
              }),
            );
            if (!attached.isCompleted) attached.complete(socket);
          } else {
            frames.add(jsonDecode(data as String) as Map<String, dynamic>);
          }
        });
      } else {
        request.response.headers.contentType = ContentType.json;
        final response = request.method == 'DELETE'
            ? {'ended': true}
            : request.uri.path.endsWith('/ticket')
            ? {'ticket': _ticket}
            : {
                'sessions': [_window('one'), _window('two')],
              };
        request.response.write(jsonEncode(response));
        await request.response.close();
      }
    });
  }
  final HttpServer server;
  final requests = <String>[];
  final tickets = <String>[];
  final frames = <Map<String, dynamic>>[];
  final sockets = <WebSocket>[];
  final attached = Completer<WebSocket>();
  CloudSshApi get api => CloudSshApi(
    ApiClient(baseUrl: 'http://127.0.0.1:${server.port}/prefix'),
    'vault',
  );
  Future<void> close() async {
    for (final socket in sockets) {
      await socket.close();
    }
    await server.close(force: true);
  }
}

void main() {
  test('cloud SSH restores a screen, streams split UTF-8, and detaches without ending', () async {
    final fixture = _Server(await HttpServer.bind('127.0.0.1', 0));
    addTearDown(fixture.close);
    final sizes = <List<int>>[];
    final attachment = await fixture.api.attach(
      'one',
      onResize: (c, r) => sizes.add([c, r]),
    );
    final output = <String>[];
    final subscription = attachment.output.listen(output.add);
    final socket = await fixture.attached.future;
    final bytes = utf8.encode('同步');
    socket.add(
      jsonEncode({
        'type': 'output',
        'sequence': 5,
        'data': base64Encode(bytes.sublist(0, 2)),
      }),
    );
    socket.add(
      jsonEncode({
        'type': 'output',
        'sequence': 6,
        'data': base64Encode(bytes.sublist(2)),
      }),
    );
    socket.add(
      jsonEncode({'type': 'resize', 'sequence': 7, 'columns': 100, 'rows': 30}),
    );
    await Future<void>.delayed(const Duration(milliseconds: 30));
    expect(output.join(), 'snapshot\r\n同步');
    expect(sizes, [
      [80, 24],
      [100, 30],
    ]);
    attachment.input('hello');
    attachment.input('\x1b[1;1R', automatic: true);
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(
      fixture.frames.map((f) => utf8.decode(base64Decode(f['data'] as String))),
      ['hello', '\x1b[1;1R'],
    );
    expect(fixture.frames.map((f) => f['automatic']), [false, true]);
    expect(fixture.tickets, [_ticket]);
    expect(fixture.requests, contains('GET /prefix/cloud-ssh/v1/connect'));
    expect(fixture.requests.any((r) => r.contains(_ticket)), isFalse);
    await attachment.close();
    await attachment.done;
    expect(attachment.remoteEnded, isFalse);
    expect(fixture.requests.any((r) => r.startsWith('DELETE')), isFalse);
    await subscription.cancel();
  });

  test(
    'a sequence gap closes only the attachment; ending is an explicit API call',
    () async {
      final fixture = _Server(await HttpServer.bind('127.0.0.1', 0));
      addTearDown(fixture.close);
      final cloud = fixture.api;
      final attachment = await cloud.attach('one', onResize: (_, _) {});
      final subscription = attachment.output.listen((_) {});
      final socket = await fixture.attached.future;
      socket.add(
        jsonEncode({
          'type': 'output',
          'sequence': 7,
          'data': base64Encode([65]),
        }),
      );
      await attachment.done.timeout(const Duration(seconds: 2));
      expect(attachment.remoteEnded, isFalse);
      expect(fixture.requests.any((r) => r.startsWith('DELETE')), isFalse);
      final windows = await cloud.list();
      expect(windows.map((s) => s.id), ['one', 'two']);
      expect(windows.map((s) => s.hostId).toSet(), {'host'});
      await cloud.stop('one');
      expect(
        fixture.requests,
        contains('DELETE /prefix/api/v1/vaults/vault/cloud-ssh/one'),
      );
      await subscription.cancel();
    },
  );

  test('remote end is distinguished from an accidental disconnect', () async {
    final fixture = _Server(await HttpServer.bind('127.0.0.1', 0));
    addTearDown(fixture.close);
    final attachment = await fixture.api.attach('one', onResize: (_, _) {});
    final subscription = attachment.output.listen((_) {});
    final socket = await fixture.attached.future;
    socket.add(jsonEncode({'type': 'ended'}));
    await attachment.done.timeout(const Duration(seconds: 2));
    expect(attachment.remoteEnded, isTrue);
    await subscription.cancel();
  });
}
