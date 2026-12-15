// THE MERGE DRIVERS A LANDING USES, as git -c arguments (15/12). A driver git has no config for is a text merge, so
// these are turned on only by the commands that merge for the factory: scripts/landing-queue.mjs and the helpers it
// calls. Absolute path to this checkout's own driver: git may run it from any directory.
import path from 'node:path';
import {fileURLToPath} from 'node:url';
const here = path.dirname(fileURLToPath(import.meta.url));
export const MERGE_DRIVERS = [
  '-c', 'merge.wa-module-map.name=factory/module-map.json by module id',
  '-c', `merge.wa-module-map.driver=node ${JSON.stringify(path.join(here, 'module-map-merge.mjs'))} %O %A %B`,
];
