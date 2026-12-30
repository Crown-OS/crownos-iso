import { readFile, writeFile } from "node:fs/promises";
import { candidate, hash, payloadFiles, qualified, serialize } from "./distribution/candidate.mjs";

async function json(file) {
  return JSON.parse(await readFile(file, "utf8"));
}

async function run(command, input, directory, output, evidence, source) {
  if (!output) throw new Error("expected payload PLATFORM TREE OUTPUT or candidate RELEASE DIRECTORY OUTPUT [REPORT RUN]");
  if (command === "payload") return writeFile(output, serialize(await payloadFiles(input, directory)));
  if (command !== "candidate") throw new Error("unknown command");
  const build = await candidate(await json(input), directory);
  if (evidence) qualified(build, await json(evidence), source);
  await writeFile(output, serialize(build));
  console.log("candidate_sha256", hash(serialize(build)));
}

run(...process.argv.slice(2)).catch(error => {
  console.error(error.message);
  process.exitCode = 1;
});
