const assert = require("node:assert/strict");
const fs = require("node:fs");
const mongoose = require("mongoose");
const { randomUUID } = require("node:crypto");

async function exercise() {
  const [url, user, password, collection, mode] = process.argv.slice(2);
  await mongoose.connect(url, {
    user, pass: fs.readFileSync(password, "utf8").replace(/\n+$/, ""),
    serverSelectionTimeoutMS: 5000,
    autoCreate: false,
    autoIndex: false,
  });
  const schema = new mongoose.Schema({
    _id: String, attempt: String, conversationId: String, message: String, createdAt: Date,
  });
  const Log = mongoose.model("Log", schema, collection);
  if (mode === "indexed") {
    schema.index({ conversationId: 1, createdAt: 1, _id: 1 });
    await Log.createIndexes();
  }
  const conversationId = randomUUID();
  const createdAt = new Date();
  const id = randomUUID();
  const write = (message, attempt) => Log.findOneAndUpdate(
    { _id: id },
    { $setOnInsert: { _id: id, conversationId, createdAt, message, attempt } },
    { new: true, upsert: true, includeResultMetadata: true }
  ).exec();
  const attempts = [randomUUID(), randomUUID()];
  const results = await Promise.all(attempts.map(async attempt => {
    try {
      return await write("first", attempt);
    } catch (error) {
      if (error.code !== 11000) throw error;
      return write("first", attempt);
    }
  }));
  assert.equal(await Log.countDocuments({ _id: id }), 1);
  const saved = await Log.findById(id);
  assert.equal(attempts.filter(attempt => attempt === saved.attempt).length, 1);
  // DocumentDB can report the same upserted ID to both writers.
  if (mode === "indexed") {
    assert.equal(results.filter(r => r.lastErrorObject.upserted === id).length, 1);
    assert.deepEqual(results.map(r => r.lastErrorObject.updatedExisting).sort(), [false, true]);
  }
  assert.equal((await write("conflict", randomUUID())).value.message, "first");
  assert.equal((await Log.findById(id)).attempt, saved.attempt);
  const second = randomUUID();
  await Log.create({ _id: second, conversationId, createdAt, message: "second" });
  const sort = { createdAt: 1, _id: 1 };
  const [cursor] = await Log.find({ conversationId }).sort(sort).limit(1);
  const page = await Log.find({ conversationId, $or: [
    { createdAt: { $gt: cursor.createdAt } },
    { createdAt: cursor.createdAt, _id: { $gt: cursor._id } },
  ] }).sort(sort);
  assert.deepEqual([cursor, ...page].map(doc => doc._id), [id, second].sort());
}

exercise().finally(() => mongoose.disconnect()).catch(error => {
  console.error(error);
  process.exitCode = 1;
});
