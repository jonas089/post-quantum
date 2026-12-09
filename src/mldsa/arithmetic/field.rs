use std::{ops::{Add, Div, Mul, Sub}};

#[derive(Debug, Clone, Copy, PartialEq)]
pub struct F{
    pub value: u32,
    pub q: u32
}

impl F{
    pub fn new(value: u32, q: u32) -> Self{
        Self { value, q }
    }
    pub fn add_u32(&self, rhs: u32) -> Self{
        let res = (self.value as u64 + rhs as u64) % self.q as u64;
        assert!(res < self.q as u64);
        Self::new(res as u32, self.q)
    }
    pub fn sub_u32(&self, rhs: u32) -> Self{
        let res = (self.value as u64 + self.q as u64 - rhs as u64) % self.q as u64;
        assert!(res < self.q as u64);
        Self::new(res as u32, self.q)
    }
    pub fn mul_u32(&self, rhs: u32) -> Self{
        let res = (self.value as u64 * rhs as u64) % self.q as u64;
        assert!(res < self.q as u64);
        Self::new(res as u32, self.q)
    }
    pub fn div_u32(&self, rhs: u32) -> Self{
        let res = (self.value as u64 / rhs as u64) % self.q as u64;
        assert!(res < self.q as u64);
        Self::new(res as u32, self.q)
    }
}

impl Add for F{
    type Output = Self;
    fn add(self, rhs: Self) -> Self{
        assert_eq!(self.q, rhs.q);
        let res = (self.value as u64 + rhs.value as u64) % self.q as u64;
        assert!(res < self.q as u64);
        Self::new(res as u32, self.q)
    }
}

impl Add<&F> for F{
    type Output = Self;
    fn add(self, rhs: &Self) -> Self{
        assert_eq!(self.q, rhs.q);
        let res = (self.value as u64 + rhs.value as u64) % self.q as u64;
        assert!(res < self.q as u64);
        Self::new(res as u32, self.q) 
    }
}

impl Sub for F{
    type Output = Self;
    fn sub(self, rhs: Self) -> Self{
        assert_eq!(self.q, rhs.q);
        let res = (self.value as u64 + self.q as u64 - rhs.value as u64) % self.q as u64;
        assert!(res < self.q as u64);
        Self::new(res as u32, self.q)
    }
}

impl Sub<&F> for F{
    type Output = Self;
    fn sub(self, rhs: &Self) -> Self{
        assert_eq!(self.q, rhs.q);
        let res = (self.value as u64 + self.q as u64 - rhs.value as u64) % self.q as u64;
        assert!(res < self.q as u64);
        Self::new(res as u32, self.q)
    } 
}

impl Mul for F{
    type Output = Self;
    fn mul(self, rhs: Self) -> Self{
        assert_eq!(self.q, rhs.q);
        let res = (self.value as u64 * rhs.value as u64) % self.q as u64;
        assert!(res < self.q as u64);
        Self::new(res as u32, self.q)
    }
}

impl Mul<&F> for F{
    type Output = Self;
    fn mul(self, rhs: &Self) -> Self{
        assert_eq!(self.q, rhs.q);
        let res = (self.value as u64 * rhs.value as u64) % self.q as u64;
        assert!(res < self.q as u64);
        Self::new(res as u32, self.q)
    }
}

impl Div for F{
    type Output = Self;
    fn div(self, rhs: Self) -> Self{
        assert_eq!(self.q, rhs.q);
        let res = (self.value as u64 / rhs.value as u64) % self.q as u64;
        assert!(res < self.q as u64);
        Self::new(res as u32, self.q)
    }
}

impl Div<&F> for F{
    type Output = Self;
    fn div(self, rhs: &Self) -> Self{
        assert_eq!(self.q, rhs.q);
        let res = (self.value as u64 / rhs.value as u64) % self.q as u64;
        assert!(res < self.q as u64);
        Self::new(res as u32, self.q)
    }
}

#[cfg(test)]
mod field_tests{
    use crate::mldsa::arithmetic::field::F;
    #[test]
    fn test_add_overflow(){
        let f = F::new(u32::MAX, 10u32);
        let ff = F::new(u32::MAX, 10u32);
        let fff = f + ff;
        assert_eq!(fff.value, 0);
    }
    
    #[test]
    fn test_mul_overflow(){
        let f = F::new(u32::MAX, u32::MAX - 1);
        let ff = F::new(u32::MAX, u32::MAX - 1);
        let fff = f * ff;
        assert_eq!(fff.value, 1);

        let f = F::new(u32::MAX, u32::MAX);
        let ff = F::new(u32::MAX, u32::MAX);
        let fff = f * ff;
        assert_eq!(fff.value, 0)
    }
}