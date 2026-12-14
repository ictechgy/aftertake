//! Reading numbers the way the Mac app's `JSONDecoder` and the engine's `json_int` read them.
//!
//! JSON has one number type. Swift decodes an `Int` from `3`, `3.0` and `2e0` alike, and the engine does the
//! same on purpose (`project.py: json_int`), so both sides agree on a fix number or a slot. `serde_json`
//! refuses `3.0` for an integer, which would make a file the Mac reads unreadable here: every integer of the
//! contract goes through this module instead.

use std::fmt;

use serde::de::{self, DeserializeOwned, Deserializer, IgnoredAny, MapAccess, SeqAccess, Visitor};
use serde::{Deserialize, Serialize, Serializer};
use serde_json::Value;

/// 2^63 as a float: the first value past Swift's `Int`.
const I64_END: f64 = 9_223_372_036_854_775_808.0;

/// A float that is a whole number inside the 64-bit range, as that integer.
pub fn whole(v: f64) -> Option<i64> {
    (v.is_finite() && v.fract() == 0.0 && (-I64_END..I64_END).contains(&v)).then_some(v as i64)
}

struct WholeVisitor;

impl<'de> Visitor<'de> for WholeVisitor {
    type Value = i64;

    fn expecting(&self, f: &mut fmt::Formatter) -> fmt::Result {
        f.write_str("a whole number (3, 3.0 or 2e0) that fits in 64 bits")
    }
    fn visit_i64<E: de::Error>(self, v: i64) -> Result<i64, E> {
        Ok(v)
    }
    fn visit_u64<E: de::Error>(self, v: u64) -> Result<i64, E> {
        i64::try_from(v).map_err(|_| E::invalid_value(de::Unexpected::Unsigned(v), &self))
    }
    fn visit_f64<E: de::Error>(self, v: f64) -> Result<i64, E> {
        whole(v).ok_or_else(|| E::invalid_value(de::Unexpected::Float(v), &self))
    }
}

/// A required integer: a whole number however it is written; anything else fails the file, as on the Mac.
pub fn int<'de, D: Deserializer<'de>>(d: D) -> Result<i64, D::Error> {
    d.deserialize_any(WholeVisitor)
}

/// An `Int32` (a process id).
pub fn int32<'de, D: Deserializer<'de>>(d: D) -> Result<i32, D::Error> {
    let v = int(d)?;
    i32::try_from(v).map_err(|_| de::Error::custom(format!("{v} does not fit in 32 bits")))
}

/// An optional integer: missing or null is none; a value that is there has to be a whole number.
pub fn opt_int<'de, D: Deserializer<'de>>(d: D) -> Result<Option<i64>, D::Error> {
    #[derive(Deserialize)]
    struct W(#[serde(deserialize_with = "int")] i64);
    Ok(Option::<W>::deserialize(d)?.map(|w| w.0))
}

/// A list of integers.
pub fn int_vec<'de, D: Deserializer<'de>>(d: D) -> Result<Vec<i64>, D::Error> {
    #[derive(Deserialize)]
    struct W(#[serde(deserialize_with = "int")] i64);
    Ok(Vec::<W>::deserialize(d)?.into_iter().map(|w| w.0).collect())
}

/// A value read leniently: the wrong type there is none, not a broken file (`try? decodeIfPresent` in Swift).
pub fn lenient<'de, D: Deserializer<'de>, T: DeserializeOwned>(d: D) -> Result<Option<T>, D::Error> {
    let v = Value::deserialize(d)?;
    Ok(serde_json::from_value(v).ok())
}

/// A finite number read leniently (an int is a number too).
pub fn lenient_f64<'de, D: Deserializer<'de>>(d: D) -> Result<Option<f64>, D::Error> {
    Ok(lenient::<D, f64>(d)?.filter(|v| v.is_finite()))
}

/// Swift's `@LenientInt`: an integer where the file may hold anything. A "3", a 2.5, a bool or a list reads as
/// none and the rest of the file still reads. A whole number in any spelling is that integer.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default, Hash)]
pub struct LenientInt(pub Option<i64>);

impl LenientInt {
    pub fn is_none(&self) -> bool {
        self.0.is_none()
    }
    pub fn get(&self) -> Option<i64> {
        self.0
    }
}

impl From<Option<i64>> for LenientInt {
    fn from(v: Option<i64>) -> Self {
        LenientInt(v)
    }
}

impl From<i64> for LenientInt {
    fn from(v: i64) -> Self {
        LenientInt(Some(v))
    }
}

impl Serialize for LenientInt {
    fn serialize<S: Serializer>(&self, s: S) -> Result<S::Ok, S::Error> {
        match self.0 {
            Some(v) => s.serialize_i64(v),
            None => s.serialize_none(),
        }
    }
}

struct LenientVisitor;

impl<'de> Visitor<'de> for LenientVisitor {
    type Value = LenientInt;

    fn expecting(&self, f: &mut fmt::Formatter) -> fmt::Result {
        f.write_str("anything")
    }
    fn visit_i64<E: de::Error>(self, v: i64) -> Result<LenientInt, E> {
        Ok(LenientInt(Some(v)))
    }
    fn visit_u64<E: de::Error>(self, v: u64) -> Result<LenientInt, E> {
        Ok(LenientInt(i64::try_from(v).ok()))
    }
    fn visit_f64<E: de::Error>(self, v: f64) -> Result<LenientInt, E> {
        Ok(LenientInt(whole(v)))
    }
    fn visit_bool<E: de::Error>(self, _: bool) -> Result<LenientInt, E> {
        Ok(LenientInt(None))
    }
    fn visit_str<E: de::Error>(self, _: &str) -> Result<LenientInt, E> {
        Ok(LenientInt(None))
    }
    fn visit_unit<E: de::Error>(self) -> Result<LenientInt, E> {
        Ok(LenientInt(None))
    }
    fn visit_none<E: de::Error>(self) -> Result<LenientInt, E> {
        Ok(LenientInt(None))
    }
    fn visit_some<D: Deserializer<'de>>(self, d: D) -> Result<LenientInt, D::Error> {
        d.deserialize_any(LenientVisitor)
    }
    fn visit_seq<A: SeqAccess<'de>>(self, mut seq: A) -> Result<LenientInt, A::Error> {
        while seq.next_element::<IgnoredAny>()?.is_some() {}
        Ok(LenientInt(None))
    }
    fn visit_map<A: MapAccess<'de>>(self, mut map: A) -> Result<LenientInt, A::Error> {
        while map.next_entry::<IgnoredAny, IgnoredAny>()?.is_some() {}
        Ok(LenientInt(None))
    }
}

impl<'de> Deserialize<'de> for LenientInt {
    fn deserialize<D: Deserializer<'de>>(d: D) -> Result<Self, D::Error> {
        d.deserialize_any(LenientVisitor)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[derive(Deserialize, Debug, PartialEq)]
    struct Row {
        #[serde(deserialize_with = "int")]
        n: i64,
        #[serde(default, deserialize_with = "opt_int")]
        o: Option<i64>,
        #[serde(default)]
        l: LenientInt,
    }

    fn row(s: &str) -> Result<Row, serde_json::Error> {
        serde_json::from_str(s)
    }

    #[test]
    fn a_whole_number_reads_as_an_integer_however_it_is_written() {
        for (text, want) in [("3", 3), ("3.0", 3), ("2e0", 2), ("-4.0", -4), ("1e3", 1000), ("0", 0)] {
            assert_eq!(row(&format!("{{\"n\": {text}}}")).unwrap().n, want, "{text}");
            assert_eq!(row(&format!("{{\"n\": 1, \"o\": {text}}}")).unwrap().o, Some(want), "{text}");
            assert_eq!(row(&format!("{{\"n\": 1, \"l\": {text}}}")).unwrap().l, LenientInt(Some(want)), "{text}");
        }
        assert_eq!(row("{\"n\": 9223372036854775807}").unwrap().n, i64::MAX);
    }

    #[test]
    fn what_is_not_a_whole_number_fails_a_required_integer() {
        // the Mac app's decoder refuses these too, and the engine's json_int reads them as no number
        for text in ["3.5", "\"3\"", "true", "null", "[3]", "{}", "1e19", "9223372036854775808", "-1e19"] {
            assert!(row(&format!("{{\"n\": {text}}}")).is_err(), "{text}");
        }
        for text in ["3.5", "\"3\"", "true", "[3]", "1e19"] {
            assert!(row(&format!("{{\"n\": 1, \"o\": {text}}}")).is_err(), "{text}");
        }
        assert_eq!(row("{\"n\": 1, \"o\": null}").unwrap().o, None);
        assert_eq!(row("{\"n\": 1}").unwrap(), Row { n: 1, o: None, l: LenientInt(None) });
    }

    #[test]
    fn a_lenient_integer_reads_anything_else_as_none() {
        for text in ["3.5", "\"3\"", "true", "null", "[3, [4]]", "{\"a\": {\"b\": 1}}", "1e19", "18446744073709551615"] {
            assert_eq!(row(&format!("{{\"n\": 1, \"l\": {text}}}")).unwrap().l, LenientInt(None), "{text}");
        }
        assert_eq!(serde_json::to_string(&LenientInt(Some(3))).unwrap(), "3");
        assert_eq!(serde_json::to_string(&LenientInt(None)).unwrap(), "null");
    }

    #[test]
    fn a_process_id_is_thirty_two_bits() {
        #[derive(Deserialize)]
        struct P(#[serde(deserialize_with = "int32")] i32);
        assert_eq!(serde_json::from_str::<P>("4321.0").unwrap().0, 4321);
        assert!(serde_json::from_str::<P>("4294967296").is_err());
    }
}
