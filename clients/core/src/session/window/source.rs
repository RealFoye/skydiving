use serde_json::Value;

/// A task.updated list can contain old terminal entries. Require the active
/// user task first and bind the result to this pipe and one local nonce.
pub(super) struct Lookup {
    goal: String,
    task: Option<Value>,
    pub(super) nonce: String,
    pub(super) excerpt: Option<String>,
}

impl Lookup {
    pub(super) fn new(goal: &str, nonce: &str) -> Result<Self, String> {
        if nonce.len() != 32
            || !nonce.bytes().all(|b| b.is_ascii_digit() || (b'a'..=b'f').contains(&b))
            || goal.chars().count() > 180
            || goal.chars().any(char::is_control)
        {
            return Err("invalid source request".into());
        }
        Ok(Self {
            goal: goal.into(),
            task: None,
            nonce: nonce.into(),
            excerpt: None,
        })
    }

    pub(super) fn track(&mut self, data: &Value) -> Result<(), String> {
        let id = &data["task_id"];
        if data["source_request"] != self.nonce
            || data["title"] != self.goal
            || data["origin"] != "user"
            || data.get("revision_id").is_some()
            || data.get("lane_id").is_some()
            || !(id.is_i64() || id.as_str().is_some_and(|s| !s.trim().is_empty()))
            || self.task.as_ref().is_some_and(|old| old != id)
        {
            return Err("unbound source request".into());
        }
        match data["state"].as_str() {
            Some("active") if data.get("source_excerpt").is_none() => self.task = Some(id.clone()),
            Some("done") if self.task.is_some() && self.excerpt.is_none() => {
                let excerpt = data["source_excerpt"]
                    .as_str()
                    .filter(|s| (1..=256).contains(&s.chars().count()) && !s.chars().any(char::is_control))
                    .ok_or("source_missing")?;
                self.excerpt = Some(excerpt.into());
            }
            _ => return Err("source_missing".into()),
        }
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn a_stale_revision_or_different_task_cannot_release_an_excerpt() {
        let nonce = "a".repeat(32);
        let mut lookup = Lookup::new("find a fact", &nonce).unwrap();
        let active = json!({"task_id":1,"origin":"user","title":"find a fact","state":"active","source_request":nonce});
        let mut done = active.clone();
        done["state"] = json!("done");
        done["source_excerpt"] = json!("2009 | Opened in 2009");
        assert!(lookup.track(&done).is_err());
        lookup.track(&active).unwrap();
        for field in ["origin", "title", "revision_id", "lane_id", "task_id", "source_request"] {
            let mut wrong = done.clone();
            wrong[field] = json!("other");
            assert!(lookup.track(&wrong).is_err());
            assert!(lookup.excerpt.is_none());
        }
        lookup.track(&done).unwrap();
        assert_eq!(lookup.excerpt.as_deref(), Some("2009 | Opened in 2009"));
        assert!(lookup.track(&done).is_err());
    }
}
