//! Moments in time: RFC 3339 in JSON, `timestamptz` in the database.
use serde::{Deserialize, Deserializer, Serialize, Serializer};
use time::{format_description::well_known::Rfc3339, Duration, OffsetDateTime};

#[derive(Clone, Copy, Debug, PartialEq, Eq, PartialOrd, Ord, sqlx::Type)]
#[sqlx(transparent)]
pub struct Moment(pub OffsetDateTime);

impl Moment {
    pub fn now() -> Self {
        Self(OffsetDateTime::now_utc())
    }

    /// Seconds since 1970.
    pub fn unix(self) -> i64 {
        self.0.unix_timestamp()
    }
}

impl std::ops::Add<Duration> for Moment {
    type Output = Self;

    fn add(self, d: Duration) -> Self {
        Self(self.0 + d)
    }
}

impl Serialize for Moment {
    fn serialize<S: Serializer>(&self, s: S) -> Result<S::Ok, S::Error> {
        time::serde::rfc3339::serialize(&self.0, s)
    }
}

impl<'de> Deserialize<'de> for Moment {
    fn deserialize<D: Deserializer<'de>>(d: D) -> Result<Self, D::Error> {
        let text = String::deserialize(d)?;
        let at = OffsetDateTime::parse(&text, &Rfc3339).map_err(serde::de::Error::custom)?;
        at.checked_to_offset(time::UtcOffset::UTC)
            .map(Self)
            .ok_or_else(|| serde::de::Error::custom("out of range"))
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn reads_and_writes_json() {
        let read = |s: &str| serde_json::from_value::<Moment>(s.into());
        let at = read("2026-03-02T09:00:00.5+09:00").unwrap();
        assert_eq!(serde_json::to_value(at).unwrap(), "2026-03-02T00:00:00.5Z");
        // Ends of the range must not panic when moved to UTC.
        for odd in ["", "soon", "2026-03-02", "2026-03-02T09:00:00"] {
            assert!(read(odd).is_err(), "{odd}");
        }
        assert!(read("9999-12-31T23:59:59-23:59").is_err());
        if let Ok(early) = read("0000-01-01T00:00:00+23:59") {
            let _ = serde_json::to_value(early);
        }
    }
}
