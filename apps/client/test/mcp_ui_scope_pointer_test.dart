// The marks McpUiScope puts into the accessibility tree are containers
// only. In a browser with accessibility on each node is an element over the
// page; a mark must never be the one that takes a click, or the text field
// under it cannot be focused with the mouse.
import 'dart:ui' as ui;

import 'package:aterm_client/mcp/mcp_ui.dart';
import 'package:aterm_client/ui/mcp_ui_scope.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  testWidgets('marks are transparent to the pointer, what is inside is not', (
    tester,
  ) async {
    final handle = tester.ensureSemantics();
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Stack(
            children: [
              McpUiScope.frame(
                'pane',
                child: const TextField(
                  decoration: InputDecoration(labelText: 'Command'),
                ),
              ),
              // A mark with nothing in the tree under it, over the field:
              // the dialog host of a pane.
              Positioned.fill(
                child: McpUiScope.frame('pane', child: const SizedBox.expand()),
              ),
            ],
          ),
        ),
      ),
    );
    final marks = <SemanticsNode>[];
    SemanticsNode? field;
    void visit(SemanticsNode node) {
      final data = node.getSemanticsData();
      if (McpUiTag.decode(data.identifier) != null) marks.add(node);
      if (data.flagsCollection.isTextField) field = node;
      node.visitChildren((child) {
        visit(child);
        return true;
      });
    }

    visit(tester.binding.pipelineOwner.semanticsOwner!.rootSemanticsNode!);
    expect(marks, hasLength(2));
    for (final mark in marks) {
      expect(
        mark.getSemanticsData().hitTestBehavior,
        ui.SemanticsHitTestBehavior.transparent,
      );
    }
    expect(field, isNotNull);
    expect(
      field!.getSemanticsData().hitTestBehavior,
      isNot(ui.SemanticsHitTestBehavior.transparent),
    );
    handle.dispose();
  });
}
