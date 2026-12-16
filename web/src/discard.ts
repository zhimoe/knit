import type { FileEntry } from './types';
import { filePaths } from './views/util';

export function discardPlan(head: string, targets: FileEntry[]) {
  const paths = [...new Set(targets.flatMap(filePaths))];
  const direct = new Set(targets.filter((file) => !head || file.untracked).flatMap(filePaths));
  return {
    paths,
    directDeletes: [...direct],
    snapshots: paths.filter((path) => !direct.has(path)),
  };
}

export function discardSummary(snapshots: string[], directDeletes: string[]) {
  const describe = (paths: string[]) =>
    paths.length > 2 ? `${paths.slice(0, 2).join('、')} 等 ${paths.length} 个路径` : paths.join('、');
  return [
    snapshots.length && `已保存快照并还原 ${describe(snapshots)}`,
    directDeletes.length && `已直接删除 ${describe(directDeletes)}（无快照）`,
  ].filter(Boolean).join('；');
}
