import { useTheme } from 'expo-router';
import { useState } from 'react';
import { Pressable, ScrollView, StyleSheet, Text, TextInput, View } from 'react-native';

import { AppInfo } from '@/components/AppInfo';
import { useSnapshot } from '@/lib/snapshot';

export default function SettingsScreen() {
  const { colors, dark } = useTheme();
  const { url, saveURL, loading, error, snapshot } = useSnapshot();
  const [editedURL, setEditedURL] = useState<string | null>(null);
  const draft = editedURL ?? url;
  const trimmedURL = draft.trim();
  const canSave = trimmedURL !== '' && trimmedURL !== url;
  const status = loading ? '読み込み中…' : error ? error : snapshot ? `Macの同期日 ${snapshot.exportedAt}` : '';

  function save() {
    if (!canSave) return;
    saveURL(trimmedURL);
    setEditedURL(null);
  }

  return (
    <ScrollView contentContainerStyle={styles.container} keyboardShouldPersistTaps="handled">
      <View style={styles.section}>
        <Text accessibilityRole="header" style={[styles.heading, { color: colors.text }]}>GistのURL</Text>
        <View style={[styles.card, { backgroundColor: colors.card, borderColor: colors.border }]}>
          <View style={[styles.inputRow, { backgroundColor: colors.background, borderColor: colors.border }]}>
            <TextInput
              accessibilityLabel="GistのURL"
              value={draft}
              onChangeText={setEditedURL}
              placeholder="https://gist.github.com/…"
              placeholderTextColor={dark ? '#a0a0a0' : '#666666'}
              autoCapitalize="none"
              autoCorrect={false}
              keyboardType="url"
              returnKeyType="done"
              onSubmitEditing={save}
              style={[styles.input, { color: colors.text }]}
            />
            <Pressable
              accessibilityRole="button"
              disabled={!canSave}
              onPress={save}
              style={({ pressed }) => [styles.save, {
                backgroundColor: canSave ? (dark ? '#9bcaff' : '#0757a6') : colors.card,
                borderColor: colors.border,
                opacity: pressed ? 0.8 : 1,
              }]}
            >
              <Text style={[styles.saveText, { color: canSave ? (dark ? '#14253b' : '#ffffff') : colors.text, opacity: canSave ? 1 : 0.55 }]}>保存</Text>
            </Pressable>
          </View>
          <Text style={[styles.hint, { color: colors.text }]}>MacのFountで「GitHub 同期…」からコピーしたURLを貼り付けます。</Text>
          {url && status ? (
            <Text accessibilityLiveRegion="polite" style={[styles.status, { color: colors.text }]}>{status}</Text>
          ) : null}
        </View>
      </View>
      <AppInfo />
    </ScrollView>
  );
}

const styles = StyleSheet.create({
  container: { alignSelf: 'center', width: '100%', maxWidth: 600, padding: 16, gap: 8 },
  section: { gap: 8 },
  heading: { fontSize: 18, fontWeight: '700' },
  card: { borderWidth: StyleSheet.hairlineWidth, borderRadius: 12, padding: 12, gap: 8 },
  inputRow: { flexDirection: 'row', borderWidth: StyleSheet.hairlineWidth, borderRadius: 8 },
  input: { flex: 1, minWidth: 0, paddingHorizontal: 10, paddingVertical: 8, fontSize: 16 },
  save: { minHeight: 48, minWidth: 68, justifyContent: 'center', alignItems: 'center', paddingHorizontal: 12, borderLeftWidth: StyleSheet.hairlineWidth, borderTopRightRadius: 7, borderBottomRightRadius: 7 },
  saveText: { fontSize: 14, fontWeight: '600' },
  hint: { fontSize: 13, opacity: 0.7 },
  status: { fontSize: 13 },
});
