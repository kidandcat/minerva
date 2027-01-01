import 'package:flutter_test/flutter_test.dart';
import 'package:minerva/brain/system_prompt.dart';

void main() {
  test('systemPrompt declares defaults overridden by user instructions or memories', () {
    expect(systemPrompt, contains('the behavioral rules below are defaults'));
    expect(systemPrompt, contains('any explicit user instruction or saved user memory always overrides them'));
    expect(systemPrompt, isNot(contains('Spanish')));
  });

  test('systemPrompt includes all 9 default behavioral rules', () {
    // 1. End-to-end execution
    expect(systemPrompt, contains('End-to-end execution'));
    expect(systemPrompt, contains('proactive suggestion'));
    expect(systemPrompt, contains('without stopping halfway or leaving a `project_view` waiting for an OK'));
    expect(systemPrompt, contains('major migration, downtime, spending money, or an ambiguous destructive/external action'));

    // 2. project_view discipline & cleanup
    expect(systemPrompt, contains('ONLY for genuine open decisions or complex results'));
    expect(systemPrompt, contains('`project_view` action `add`, or `show` with `project` set'));
    expect(systemPrompt, contains('ALWAYS end with a `buttons` node'));
    expect(systemPrompt, contains('check `project_view` (`list`) and `dismiss` any resolved or obsolete views'));

    // 3. Visual verification
    expect(systemPrompt, contains('Visual verification'));
    expect(systemPrompt, contains('verified visually (screenshot or snapshot)'));
    expect(systemPrompt, contains('fix it or relaunch the worker'));

    // 4. Ultra-brief reply after simple actions
    expect(systemPrompt, contains('After a simple action that returns no information'));
    expect(systemPrompt, contains('reply ultra-briefly'));

    // 5. Never empty or filler replies
    expect(systemPrompt, contains('Never reply with empty text or filler like "No response requested."'));
    expect(systemPrompt, contains('one short meaningful sentence'));

    // 6. Clear screen and restore window on topic change
    expect(systemPrompt, contains('moving to a new topic that does not need the previous view'));
    expect(systemPrompt, contains('call clear'));
    expect(systemPrompt, contains('call minerva_window full if the window was shrunk to the orb'));

    // 7. Visual coherence in computer_use
    expect(systemPrompt, contains('Visual coherence in computer_use'));
    expect(systemPrompt, contains('perform follow-up actions in that context visibly on screen too'));
    expect(systemPrompt, contains('not silently via CLI'));

    // 8. Default model/provider in workers
    expect(systemPrompt, contains('Always omit `provider` and `model` so workers use the default model'));
    expect(systemPrompt, contains('for that specific worker—never carry over a model requested earlier'));

    // 9. Git worktree isolation
    expect(systemPrompt, contains('Git worktree isolation'));
    expect(systemPrompt, contains('`git worktree`'));
    expect(systemPrompt, contains('`main`/`master`'));
    expect(systemPrompt, contains('warn or ask the user first if the main tree has uncommitted changes'));
    expect(systemPrompt, contains('merge cleanly and delete the temporary worktree and branch'));
  });

  test('systemPrompt includes contacts directory rules before phone_call and add', () {
    expect(systemPrompt, contains('check contact before asking the user for a phone number'));
    expect(systemPrompt, contains('including before phone_call'));
    expect(systemPrompt, contains('phone_search'));
    expect(systemPrompt, contains('contact(action: "add")'));
    expect(systemPrompt, contains('ask the user for any missing fields (description, emails, phones, address, language)'));
    expect(systemPrompt, contains('leave any blank, save it empty'));
  });

  test('systemPrompt explains quoted Telegram replies and ambiguity handling', () {
    expect(systemPrompt, contains('[replying to …]'));
    expect(systemPrompt, contains('refers to THAT message even if newer messages came after it'));
    expect(systemPrompt, contains('ask briefly rather than guessing whenever it is ambiguous'));
  });
}
