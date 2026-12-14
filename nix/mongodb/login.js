const credentials = JSON.parse(require("fs").readFileSync(process.env.IDR_MONGO_PLAN, "utf8"));
try {
  db.auth("idr", credentials.adminPassword);
} catch (error) {
  if (error.code !== 18 || !credentials.previousAdminPassword) throw error;
  db.auth("idr", credentials.previousAdminPassword);
}
