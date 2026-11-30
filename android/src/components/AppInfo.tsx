import * as Application from 'expo-application';
import Constants, { ExecutionEnvironment } from 'expo-constants';
import { useTheme } from 'expo-router';
import * as Updates from 'expo-updates';
import { StyleSheet, Text, View } from 'react-native';

const updateDateFormat = new Intl.DateTimeFormat('ja-JP', { dateStyle: 'medium', timeStyle: 'short' });

export function AppInfo() {
  const { colors } = useTheme();
  const inExpoGo = Constants.executionEnvironment === ExecutionEnvironment.StoreClient;
  const appVersion = (inExpoGo ? null : Application.nativeApplicationVersion) ?? Constants.expoConfig?.version;
  const buildNumber = inExpoGo ? null : Application.nativeBuildVersion;
  const onWeb = process.env.EXPO_OS === 'web';
  const updatesEnabled = !onWeb && Updates.isEnabled;
  const runningOTA = updatesEnabled && !Updates.isEmbeddedLaunch;
  const updateSource = updatesEnabled
    ? runningOTA ? 'OTA 更新版' : 'APK 同梱版'
    : '利用できません';

  const fields: [string, string | null | undefined][] = [
    ['アプリのバージョン', appVersion],
    ['ビルド番号', buildNumber],
    ['更新チャンネル', onWeb ? null : Updates.channel],
    ['ランタイムバージョン', onWeb ? null : Updates.runtimeVersion],
    ['適用中の更新', updateSource],
  ];
  if (runningOTA) {
    const { createdAt, updateId } = Updates;
    if (createdAt) fields.push(['更新の配信日時', updateDateFormat.format(createdAt)]);
    if (updateId) fields.push(['更新 ID', updateId]);
  }

  return (
    <View style={styles.section}>
      <Text accessibilityRole="header" style={[styles.heading, { color: colors.text }]}>Fount について</Text>
      <View style={[styles.card, { backgroundColor: colors.card, borderColor: colors.border }]}>
        {fields.map(([label, value], index) => (
          <View key={label} style={[styles.row, index > 0 && { borderTopWidth: StyleSheet.hairlineWidth, borderColor: colors.border }]}>
            <Text style={[styles.label, { color: colors.text }]}>{label}</Text>
            <Text selectable style={[styles.value, { color: colors.text }]}>{value ?? '—'}</Text>
          </View>
        ))}
      </View>
    </View>
  );
}

const styles = StyleSheet.create({
  section: { marginTop: 16, gap: 8 },
  heading: { fontSize: 18, fontWeight: '700' },
  card: { borderRadius: 12, borderWidth: StyleSheet.hairlineWidth },
  row: { paddingHorizontal: 14, paddingVertical: 10, gap: 4 },
  label: { fontSize: 13, opacity: 0.7 },
  value: { fontSize: 15, fontWeight: '600' },
});
